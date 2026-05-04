data "openstack_images_image_v2" "image" {
  name        = var.image_name
  most_recent = true
}

data "openstack_compute_flavor_v2" "flavor" {
  name = var.flavor_name
}

data "openstack_networking_network_v2" "net" {
  name = var.network_name
}

resource "openstack_blockstorage_volume_v3" "boot" {
  name     = "${var.instance_name}-boot"
  size     = var.boot_volume_size
  image_id = data.openstack_images_image_v2.image.id
}

resource "openstack_compute_instance_v2" "vm" {
  name      = var.instance_name
  flavor_id = data.openstack_compute_flavor_v2.flavor.id
  user_data = var.user_data != "" ? var.user_data : null

  block_device {
    uuid                  = openstack_blockstorage_volume_v3.boot.id
    source_type           = "volume"
    destination_type      = "volume"
    boot_index            = 0
    delete_on_termination = true
  }

  network {
    uuid = data.openstack_networking_network_v2.net.id
  }
}

resource "openstack_blockstorage_volume_v3" "data" {
  count = var.data_volume_size > 0 ? 1 : 0
  name  = "${var.instance_name}-data"
  size  = var.data_volume_size
}

resource "openstack_compute_volume_attach_v2" "data_attach" {
  count       = var.data_volume_size > 0 ? 1 : 0
  instance_id = openstack_compute_instance_v2.vm.id
  volume_id   = openstack_blockstorage_volume_v3.data[0].id
}
