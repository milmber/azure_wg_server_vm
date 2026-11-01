# WireGuard server deployment templates

This repository contains templates to provision a WireGuard server and install and configure WireGuard:

- Azure ARM: [`src/wireguard-arm-template.json`](src/wireguard-arm-template.json)
- Terraform with the HashiCorp AzureRM provider: [`wireguard-terraform.tf`](src/wireguard-terraform.tf)
- AWS CloudFormation: [`src/wireguard-cloudformation-template.yaml`](src/wireguard-cloudformation-template.yaml)

The ARM and Terraform templates deploy to Azure. The CloudFormation template is an AWS equivalent; it creates an EC2 instance and its networking resources.

## Before you deploy

Generate an SSH key pair if you do not already have one:

```sh
ssh-keygen -t rsa -b 2048
```

Use the **public** key (`.pub`) as the SSH key input. Use your public IPv4 address with a `/32` suffix (for example, `203.0.113.10/32`) as the source CIDR to restrict SSH and WireGuard ingress. The templates open SSH on TCP port 22 and WireGuard on UDP port 51820 only to that CIDR.

## Azure ARM template

You can deploy the template from the Azure portal by creating a Template Spec from `src/wireguard-arm-template.json` and deploying it at subscription scope, or create the VM directly with the Azure CLI. Sign in first with `az login`, then run this from the repository root, replacing the region and source IP as needed:

```sh
az deployment sub create \
  --name wireguard \
  --location eastus \
  --template-file src/wireguard-arm-template.json \
  --parameters \
    Deployment_SSH_PublicKey="$(cat ~/.ssh/id_rsa.pub)" \
    Deployment_Source_IP="203.0.113.10/32"
```

The template creates a resource group named `rg-wireguard-<region>` (for example, `rg-wireguard-eastus`). The deployment outputs include the VM username and public IP address. To print the public IP from the deployment:

```sh
az deployment sub show \
  --name wireguard \
  --query "properties.outputs.wgServerPublicIP.value" \
  --output tsv
```

The template creates a resource group named `rg-wireguard-<region>` (for example, `rg-wireguard-eastus`). The deployment outputs include the VM username and public IP address.

## Azure Terraform

Install Terraform, authenticate to Azure, and set `ARM_SUBSCRIPTION_ID` in your environment (or set `subscription_id` in your Terraform variables). From the repository root, create a `terraform.tfvars` file:

```hcl
location       = "eastus"
ssh_public_key = "ssh-rsa REPLACE_WITH_YOUR_PUBLIC_KEY"
source_ip      = "203.0.113.10/32"
```

Then run:

```sh
terraform init
terraform plan
terraform apply
```

Terraform creates the same Azure resources as the ARM template. The outputs provide `resource_group_name`, `wg_server_user`, and `wg_server_public_ip`. To remove the Terraform-managed resources, run `terraform destroy` from the same directory.

## AWS CloudFormation

Deploy `src/wireguard-cloudformation-template.yaml` as a CloudFormation stack in the AWS region of your choice, using the AWS console or CLI. Supply `DeploymentSSHPublicKey` and a valid `DeploymentSourceCIDR` such as `203.0.113.10/32`; the template defaults to a placeholder CIDR, so replace it at deployment. The Ubuntu AMI and instance type have defaults, and can be overridden with `UbuntuAmiParameter` and `InstanceType`.

For example, with the AWS CLI:

```sh
aws cloudformation deploy \
  --template-file src/wireguard-cloudformation-template.yaml \
  --stack-name wireguard-server \
  --parameter-overrides \
    DeploymentSSHPublicKey="ssh-rsa REPLACE_WITH_YOUR_PUBLIC_KEY" \
    DeploymentSourceCIDR="203.0.113.10/32"
```

The stack outputs the WireGuard server username and public IP address. Delete the stack to remove its resources.
