# The lab's VMs, one for each entry in vms.auto.tfvars.json. Run it with "lab
# plan" and "lab apply", which fill in the server's settings and the token.
terraform {
  required_version = "~> 1.13"
  required_providers {
    proxmox = {
      source  = "bpg/proxmox"
      version = "0.127.0"
    }
  }
}

provider "proxmox" {} # address and token come from the environment

variable "node" { type = string }
variable "pool" { type = string }
variable "storage" { type = string }
variable "template" { type = number }
variable "first_id" { type = number }
variable "lab_net" { type = string }
variable "ssh_keys" { type = list(string) }

variable "vms" {
  description = "name = { address, cores, memory (MB), disk (GB), template, user }"
  type = map(object({
    address  = number
    cores    = optional(number, 2)
    memory   = optional(number, 2048)
    disk     = optional(number, 20)
    template = optional(number)
    user     = optional(string, "lab")
  }))
  default = {}

  # These catch mistakes. What the token can do is decided on the Proxmox server.
  validation {
    condition     = length(var.vms) <= 10
    error_message = "More than 10 lab VMs. Raise the limit in main.tf if the server has room."
  }
  validation {
    condition     = alltrue([for v in var.vms : v.cores <= 8 && v.memory <= 16384 && v.disk <= 100])
    error_message = "A VM is larger than 8 cores, 16384 MB or 100 GB. Raise the limit in main.tf if the server has room."
  }
  validation {
    condition     = alltrue([for v in var.vms : v.address >= 10 && v.address <= 199])
    error_message = "address has to be from 10 to 199."
  }
  validation {
    condition     = length(distinct([for v in var.vms : v.address])) == length(var.vms)
    error_message = "Two VMs have the same address."
  }
  validation {
    condition     = alltrue([for n, v in var.vms : can(regex("^[a-z][a-z0-9-]{0,40}$", n))])
    error_message = "A VM's name has to be lower-case letters, digits and hyphens."
  }
}

resource "proxmox_virtual_environment_vm" "lab" {
  for_each = var.vms

  name            = each.key
  description     = "Lab VM, managed by OpenCode"
  node_name       = var.node
  vm_id           = var.first_id + each.value.address
  pool_id         = var.pool
  on_boot         = false
  stop_on_destroy = true # there is no guest agent to shut it down with

  clone {
    vm_id        = coalesce(each.value.template, var.template)
    datastore_id = var.storage
    full         = true
  }

  cpu {
    cores = each.value.cores
    type  = "host"
  }

  memory {
    dedicated = each.value.memory
  }

  disk {
    interface    = "scsi0"
    datastore_id = var.storage
    size         = each.value.disk
    discard      = "on"
    iothread     = true
  }

  initialization {
    datastore_id = var.storage
    interface    = "ide2"

    ip_config {
      ipv4 {
        address = "${var.lab_net}.${each.value.address}/24"
        gateway = "${var.lab_net}.1"
      }
    }

    dns {
      servers = ["${var.lab_net}.1"]
    }

    user_account {
      username = each.value.user
      keys     = var.ssh_keys
    }
  }

  # No network_device here: each VM keeps its template's card, on the lab's own
  # network. The token may not change it.
}

output "addresses" {
  value = { for n, v in var.vms : n => "${var.lab_net}.${v.address}" }
}
