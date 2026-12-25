# Run the image build

Create a fine-grained GitHub token for this repository with **Actions: Read and write** permission, then export it in your shell:

```bash
export GH_TOKEN="YOUR_TOKEN"
curl -fsSL https://raw.githubusercontent.com/drewfranklinaustin/custom-raspberry-pi-image-SD-card-and-nvme/refs/heads/main/run-build.sh | bash
```

This dispatches the `Build Raspberry Pi image` workflow on `main`; it does not download the image to the Raspberry Pi. When the workflow completes, download the `raspios-trixie-arm64` artifact from that run in the repository's **Actions** tab. No `sudo` is needed to trigger the workflow.
