export GH_TOKEN="YOUR_TOKEN"
curl -fsSL https://raw.githubusercontent.com/drewfranklinaustin/custom-raspberry-pi-image-SD-card-and-nvme/refs/heads/main/run-build.sh | bash




Read Build Process if you want to do this yourself

(https://github.com/drewfranklinaustin/custom-raspberry-pi-image-SD-card-and-nvme/blob/main/Build%20Process.md)

Stage 2 reuses an existing full-size SD swap partition on retry instead of deleting and formatting it again.
