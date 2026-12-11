# The state bucket is per project, so it is passed at init:
# terraform init -backend-config="bucket=<project_id>-igniteiq-tfstate". In Cloud Shell,
# bootstrap_state.sh still rewrites this file with the bucket. CI uses -backend=false.
terraform {
  backend "gcs" {
    prefix = "depot"
  }
}
