output "instance_id" {
  description = "OpenStack instance UUID"
  value       = openstack_compute_instance_v2.vm.id
}

output "instance_name" {
  description = "OpenStack instance name"
  value       = openstack_compute_instance_v2.vm.name
}

output "instance_access_ip" {
  description = "Primary access IP address (Neutron-assigned)"
  value       = openstack_compute_instance_v2.vm.access_ip_v4
}

output "instance_network" {
  description = "All network attachments (name, fixed_ip, mac)"
  value = [
    for n in openstack_compute_instance_v2.vm.network : {
      name     = n.name
      fixed_ip = n.fixed_ip_v4
      mac      = n.mac
    }
  ]
}

output "boot_volume_id" {
  description = "Boot Cinder volume ID"
  value       = openstack_blockstorage_volume_v3.boot.id
}

output "data_volume_id" {
  description = "Data Cinder volume ID (null if not requested)"
  value       = length(openstack_blockstorage_volume_v3.data) > 0 ? openstack_blockstorage_volume_v3.data[0].id : null
}
