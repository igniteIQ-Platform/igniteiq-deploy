# The bucket is per project, so it is passed at init: scripts/deploy.sh runs
# terraform init -backend-config="bucket=<project>-igniteiq-tfstate". CI uses -backend=false.
terraform {
  backend "gcs" {
    prefix = "depot"
  }
}
