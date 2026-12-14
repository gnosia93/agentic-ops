#!/usr/bin/env bash
# Runs ON the AMI build instance (EKS-optimized Amazon Linux 2023, Kubernetes 1.36/1.37).
# Installs the AWS Nitro Sandbox runtime so the node can run `runtimeClassName: isolated-sandbox` pods.
#
# Adapted from the official provisioner in awslabs/amazon-eks-ami:
#   templates/al2023/provisioners/install-pod-isolation.sh (+ templates/al2023/runtime/pod-isolation/*)
# Docs: https://docs.aws.amazon.com/eks/latest/userguide/sandboxing-ami-create-update.html
#
# Required env: KUBERNETES_VERSION (e.g. 1.36.7)  BUNDLE_DATE (e.g. 2026-12-10)
set -euo pipefail

: "${KUBERNETES_VERSION:?}" "${BUNDLE_DATE:?}"
BUCKET=amazon-eks; BUCKET_REGION=us-west-2
BUNDLE="s3://${BUCKET}/${KUBERNETES_VERSION}/${BUNDLE_DATE}"
MIN_KERNEL="1:6.18.51"              # first AL2023 kernel with the Nitro Sandbox driver extensions
FIRECRACKER_VERSION="${FIRECRACKER_VERSION:-v1.18.0}"
IMAGES_DIR=/var/lib/nitro-sandbox-images
STATE_DIR=/var/lib/nitro-sandbox
SHIM=containerd-shim-nitro-sandbox-v2
WORK=$(mktemp -d)

case "$(uname -m)" in
  x86_64) ARCH=x86_64; GARCH=amd64 ;;
  aarch64) ARCH=aarch64; GARCH=arm64 ;;
  *) echo "unsupported arch" >&2; exit 1 ;;
esac

s3get() {  # s3get <s3-uri> <dest>  (public bucket: retry unsigned)
  aws s3 cp --quiet --region "$BUCKET_REGION" "$1" "$2" 2>/dev/null ||
    aws s3 cp --quiet --no-sign-request --region "$BUCKET_REGION" "$1" "$2"
}
fetch_verified() {  # fetch_verified <s3-dir> <name> <dest>: download + check the .sha256 sidecar
  s3get "$1/$2" "$WORK/$2"
  s3get "$1/$2.sha256" "$WORK/$2.sha256"
  [ "$(awk '{print $1}' "$WORK/$2.sha256")" = "$(sha256sum "$WORK/$2" | awk '{print $1}')" ] ||
    { echo "checksum mismatch: $2" >&2; exit 1; }
  sudo install -D -m 0644 "$WORK/$2" "$3"; rm -f "$WORK/$2"
  echo "  -> $3 (sha256 ok)"
}

echo "== [1/7] packages: erofs-utils (the shim builds erofs images of container rootfs)"
sudo dnf install -y -q erofs-utils

echo "== [2/7] host kernel >= ${MIN_KERNEL#1:} (Nitro Sandbox support is in the stock AL2023 6.18 kernel)"
sudo dnf install -y -q "kernel6.18 >= ${MIN_KERNEL}"

echo "== [3/7] boot arg: reserve the Nitro Sandbox memory pool"
sudo grubby --update-kernel=ALL --args="nitro_enclaves.mempool=95%-1G"
. /etc/default/grub
grep -q nitro_enclaves.mempool <<<"${GRUB_CMDLINE_LINUX:-}" ||
  sudo sed -i "s|^GRUB_CMDLINE_LINUX=\"\(.*\)\"|GRUB_CMDLINE_LINUX=\"\1 nitro_enclaves.mempool=95%-1G\"|" /etc/default/grub

echo "== [4/7] Firecracker + jailer ${FIRECRACKER_VERSION} (the microVM monitor)"
FC="firecracker-${FIRECRACKER_VERSION}-${ARCH}.tgz"
URL="https://github.com/firecracker-microvm/firecracker/releases/download/${FIRECRACKER_VERSION}/${FC}"
curl -fsSL --retry 3 -o "$WORK/$FC" "$URL"
[ "$(curl -fsSL --retry 3 "$URL.sha256.txt" | awk '{print $1}')" = "$(sha256sum "$WORK/$FC" | awk '{print $1}')" ] ||
  { echo "firecracker checksum mismatch" >&2; exit 1; }
tar -xzf "$WORK/$FC" -C "$WORK"
for b in firecracker jailer; do
  sudo install -m 0755 "$WORK/release-${FIRECRACKER_VERSION}-${ARCH}/${b}-${FIRECRACKER_VERSION}-${ARCH}" "/usr/bin/$b"
done

echo "== [5/7] Nitro Sandbox runtime (shim / CRI proxy) and guest image (EIF + disk)"
sudo install -d -m 0755 "$IMAGES_DIR" "$STATE_DIR"
fetch_verified "$BUNDLE/nitro-sandboxes-runtime/linux/$GARCH" nitro-sandboxes-runtime.tar.gz "$WORK/rt/runtime.tgz"
sudo tar -xzf "$WORK/rt/runtime.tgz" -C "$WORK/rt" "$SHIM"
sudo install -m 0755 "$WORK/rt/$SHIM" "/usr/bin/$SHIM"
fetch_verified "$BUNDLE/nitro-sandbox-guest/linux/$GARCH" nitro-sandbox-guest.eif "$IMAGES_DIR/latest.eif"
fetch_verified "$BUNDLE/nitro-sandbox-guest/linux/$GARCH" nitro-sandbox-guest-disk.img "$IMAGES_DIR/latest-disk.img"
sudo ln -sf latest-disk.img "$IMAGES_DIR/rootfs.ext4"   # the shim looks for rootfs.ext4 next to the EIF

sudo tee /etc/containerd/nitro-sandbox.toml >/dev/null <<'EOF'
# containerd-shim-nitro-sandbox-v2 / cri-proxy configuration
kernel_path = "/var/lib/nitro-sandbox-images/latest.eif"
cpu_overcommit = true        # host-schedule sandbox vCPUs instead of dedicating whole cores
pcie_slots = 110             # target concurrent sandboxes per node
data_base_dir = "/var/lib/nitro-sandbox"
format_overlay = true
EOF
echo tun | sudo tee /etc/modules-load.d/nitro-sandbox.conf >/dev/null   # one TAP device per microVM

echo "== [6/7] CRI proxy between kubelet and containerd"
sudo tee /etc/systemd/system/cri-proxy.service >/dev/null <<'EOF'
[Unit]
Description=CRI Proxy for nitro-sandbox
After=containerd.service
Requires=containerd.service
Before=kubelet.service

[Service]
ExecStart=/usr/bin/containerd-shim-nitro-sandbox-v2 cri-proxy \
  --listen /run/nitro-sandbox/cri-proxy.sock \
  --containerd /run/containerd/containerd.sock
RuntimeDirectory=nitro-sandbox
RuntimeDirectoryPreserve=yes
Restart=always
RestartSec=5

[Install]
WantedBy=multi-user.target
EOF
sudo install -d /etc/systemd/system/kubelet.service.d
printf '[Unit]\nPartOf=cri-proxy.service\n' | sudo tee /etc/systemd/system/kubelet.service.d/restart-with-cri-proxy.conf >/dev/null
sudo systemctl daemon-reload
sudo systemctl enable cri-proxy.service

echo "== [7/7] nodeadm drop-in: containerd runtime handlers + kubelet -> CRI proxy + node label"
# nodeadm regenerates containerd/kubelet config on every boot, so configure them through a NodeConfig drop-in.
sudo install -d /etc/eks/nodeadm.d
sudo tee /etc/eks/nodeadm.d/10-pod-isolation.yaml >/dev/null <<'EOF'
apiVersion: node.eks.aws/v1alpha1
kind: NodeConfig
spec:
  containerd:
    config: |
      [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.isolated-sandbox]
      runtime_type = "io.containerd.nitro-sandbox.v2"
      sandboxer = "shim"
      privileged_without_host_devices = true

      [plugins.'io.containerd.cri.v1.runtime'.containerd.runtimes.confidential-sandbox]
      runtime_type = "io.containerd.nitro-sandbox.v2"
      sandboxer = "shim"
      privileged_without_host_devices = true

      # the shim reads compressed layer blobs, so they must be kept
      [plugins.'io.containerd.cri.v1.images']
      discard_unpacked_layers = false
  kubelet:
    config:
      containerRuntimeEndpoint: "unix:///run/nitro-sandbox/cri-proxy.sock"
    flags:
      - "--node-labels=eks.amazonaws.com/nitro-sandbox=true"
EOF

rm -rf "$WORK"
echo "NITRO_SANDBOX_INSTALL_OK kernel=$(rpm -q --last kernel6.18 | head -1 | awk '{print $1}') shim=$(/usr/bin/$SHIM --version 2>/dev/null | head -1)"
