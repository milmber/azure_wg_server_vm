terraform {
  required_providers {
    azurerm = {
      source  = "hashicorp/azurerm"
      version = ">= 4.0, < 5.0"
    }
  }
}

provider "azurerm" {
  subscription_id = var.subscription_id

  features {}
}

variable "location" {
  description = "Azure region in which to create the WireGuard server."
  type        = string
}

variable "ssh_public_key" {
  description = "SSH public key for the wg VM account."
  type        = string
}

variable "source_ip" {
  description = "IP address or CIDR range allowed to access SSH and WireGuard."
  type        = string
}

variable "subscription_id" {
  description = "Azure subscription ID. Can be omitted when ARM_SUBSCRIPTION_ID is set."
  type        = string
  default     = null
  nullable    = true
}

data "azurerm_client_config" "current" {}

locals {
  resource_group_name = "rg-wireguard-${var.location}"
  unique_name         = substr(sha256(data.azurerm_client_config.current.subscription_id), 0, 13)
  vnet_name           = "wg-vm-vnet-${local.unique_name}"
  vm_name             = "wg-vm-${var.location}-${local.unique_name}"
}

resource "azurerm_resource_group" "wireguard" {
  name     = local.resource_group_name
  location = var.location
}

resource "azurerm_network_security_group" "wireguard" {
  name                = "wg-vm-nsg-${local.unique_name}"
  location            = azurerm_resource_group.wireguard.location
  resource_group_name = azurerm_resource_group.wireguard.name
}

resource "azurerm_network_security_rule" "ssh" {
  name                        = "SSH"
  priority                    = 300
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Tcp"
  source_port_range           = "*"
  destination_port_range      = "22"
  source_address_prefix       = var.source_ip
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.wireguard.name
  network_security_group_name = azurerm_network_security_group.wireguard.name
}

resource "azurerm_network_security_rule" "wireguard" {
  name                        = "51820"
  priority                    = 310
  direction                   = "Inbound"
  access                      = "Allow"
  protocol                    = "Udp"
  source_port_range           = "*"
  destination_port_range      = "51820"
  source_address_prefix       = var.source_ip
  destination_address_prefix  = "*"
  resource_group_name         = azurerm_resource_group.wireguard.name
  network_security_group_name = azurerm_network_security_group.wireguard.name
}

resource "azurerm_public_ip" "wireguard" {
  name                = "wg-vm-ip-${local.unique_name}"
  location            = azurerm_resource_group.wireguard.location
  resource_group_name = azurerm_resource_group.wireguard.name
  allocation_method   = "Static"
  sku                 = "Standard"
  ip_version          = "IPv4"
  idle_timeout_in_minutes = 4
}

resource "azurerm_virtual_network" "wireguard" {
  name                = local.vnet_name
  location            = azurerm_resource_group.wireguard.location
  resource_group_name = azurerm_resource_group.wireguard.name
  address_space       = ["10.0.0.0/24"]
}

resource "azurerm_subnet" "wireguard" {
  name                            = "default"
  resource_group_name             = azurerm_resource_group.wireguard.name
  virtual_network_name            = azurerm_virtual_network.wireguard.name
  address_prefixes                = ["10.0.0.0/24"]
  private_endpoint_network_policies = "Enabled"
  private_link_service_network_policies_enabled = true
}

resource "azurerm_network_interface" "wireguard" {
  name                = "wg-vm-iface-${local.unique_name}"
  location            = azurerm_resource_group.wireguard.location
  resource_group_name = azurerm_resource_group.wireguard.name
  ip_forwarding_enabled = true

  ip_configuration {
    name                          = "ipconfig1"
    subnet_id                     = azurerm_subnet.wireguard.id
    private_ip_address_allocation = "Dynamic"
    public_ip_address_id          = azurerm_public_ip.wireguard.id
    primary                       = true
  }

  network_security_group_id = azurerm_network_security_group.wireguard.id
}

resource "azurerm_linux_virtual_machine" "wireguard" {
  name                            = local.vm_name
  computer_name                   = local.vm_name
  location                        = azurerm_resource_group.wireguard.location
  resource_group_name             = azurerm_resource_group.wireguard.name
  size                            = "Standard_B1ms"
  admin_username                  = "wg"
  disable_password_authentication = true
  network_interface_ids           = [azurerm_network_interface.wireguard.id]

  admin_ssh_key {
    username   = "wg"
    public_key = var.ssh_public_key
  }

  os_disk {
    name                 = "wg-vm-${var.location}-disk-${local.unique_name}"
    caching              = "ReadWrite"
    storage_account_type = "Premium_LRS"
    disk_size_gb         = 30
  }

  source_image_reference {
    publisher = "Canonical"
    offer     = "ubuntu-24_04-lts"
    sku       = "server"
    version   = "latest"
  }
}

resource "azurerm_virtual_machine_run_command" "update_packages" {
  name               = "updatePackages"
  location           = azurerm_resource_group.wireguard.location
  virtual_machine_id = azurerm_linux_virtual_machine.wireguard.id

  source {
    script = "bash -c 'set -e; apt-get update; apt-get install -y unattended-upgrades; unattended-upgrades --verbose || true; apt-get upgrade -y 2>&1'"
  }
}

resource "azurerm_virtual_machine_run_command" "enable_ip_forwarding" {
  name               = "enableIPForwarding"
  location           = azurerm_resource_group.wireguard.location
  virtual_machine_id = azurerm_linux_virtual_machine.wireguard.id

  source {
    script = "bash -c 'set -e; printf \"net.ipv4.ip_forward=1\\nnet.ipv6.conf.all.forwarding=1\\n\" > /etc/sysctl.d/99-wg-forwarding.conf; sysctl --system 2>&1'"
  }

  depends_on = [azurerm_virtual_machine_run_command.update_packages]
}

resource "azurerm_virtual_machine_run_command" "setup_wireguard" {
  name               = "setupWireGuard"
  location           = azurerm_resource_group.wireguard.location
  virtual_machine_id = azurerm_linux_virtual_machine.wireguard.id

  source {
    script_uri = "https://raw.githubusercontent.com/milmber/azure_wg_server_vm/refs/heads/main/src/setup_wireguard.sh"
  }

  depends_on = [azurerm_virtual_machine_run_command.enable_ip_forwarding]
}

resource "azurerm_virtual_machine_run_command" "install_qrencode" {
  name               = "installQrencode"
  location           = azurerm_resource_group.wireguard.location
  virtual_machine_id = azurerm_linux_virtual_machine.wireguard.id

  source {
    script = "bash -c 'apt-get install qrencode -y 2>&1'"
  }

  depends_on = [azurerm_virtual_machine_run_command.setup_wireguard]
}

resource "azurerm_virtual_machine_run_command" "cleanup_packages" {
  name               = "cleanupPackages"
  location           = azurerm_resource_group.wireguard.location
  virtual_machine_id = azurerm_linux_virtual_machine.wireguard.id

  source {
    script = "bash -c 'apt-get autoremove -y; apt-get clean 2>&1'"
  }

  depends_on = [azurerm_virtual_machine_run_command.install_qrencode]
}

output "resource_group_name" {
  description = "Name of the resource group hosting the WireGuard server."
  value       = azurerm_resource_group.wireguard.name
}

output "wg_server_user" {
  description = "Username created on the WireGuard server."
  value       = "wg"
}

output "wg_server_public_ip" {
  description = "Public IPv4 address assigned to the WireGuard server."
  value       = azurerm_public_ip.wireguard.ip_address
}
