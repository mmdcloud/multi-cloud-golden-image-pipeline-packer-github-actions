# ==============================================================================
# GCP Provider Variables
# ==============================================================================
gcp_project_id       = "encoded-alpha-457108-e8"
gcp_zone             = "us-central1-a"
gcp_machine_type     = "e2-medium"
gcp_network          = "default"
gcp_subnetwork       = "packer-subnet"
gcp_omit_external_ip = false
gcp_use_internal_ip  = false
gcp_use_iap          = false

# Customer-Managed Encryption Key (CMEK) full resource ID (Optional)
# Format: projects/<project>/locations/<location>/keyRings/<keyRing>/cryptoKeys/<key>
gcp_cmek_key = ""

# Storage regions for the resulting Compute Engine image
gcp_image_storage_locations = ["us"]