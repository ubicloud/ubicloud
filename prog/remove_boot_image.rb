# frozen_string_literal: true

class Prog::RemoveBootImage < Prog::Base
  subject_is :boot_image

  label def start
    boot_image.update(activated_at: nil)
    hop_wait_volumes
  end

  label def wait_volumes
    nap 30 unless boot_image.vm_storage_volumes_dataset.empty?
    nap 30 unless ember_templates_using_it.empty?
    hop_remove
  end

  label def remove
    boot_image.vm_host.sshable.cmd("sudo rm -f :path", path: boot_image.path)

    hop_update_database
  end

  label def update_database
    StorageDevice.where(vm_host_id: boot_image.vm_host.id, name: "DEFAULT").update(
      available_storage_gib: Sequel[:available_storage_gib] + boot_image.size_gib,
    )
    boot_image.destroy
    pop "Boot image was removed."
  end

  # A template's copy on the host restores from its images, so they stay
  # until the copy is deleted.
  def ember_templates_using_it
    image = "#{boot_image.name}-#{boot_image.version}"
    EmberTemplate
      .where(id: EmberTemplateHost.where(vm_host_id: boot_image.vm_host_id).select(:ember_template_id))
      .where(Sequel.|({root_image: image}, {data_image: image}))
  end
end
