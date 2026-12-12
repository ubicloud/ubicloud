terraform {
  required_providers {
    ubicloud = {
      source = "ubicloud/ubicloud"
    }
  }
}

# api_token may be set here, or may instead come from the UBICLOUD_API_TOKEN environment variable.
provider "ubicloud" {
  project_id = "pjkkmx0f2vke4h36nk9cm8v8q0"
}
