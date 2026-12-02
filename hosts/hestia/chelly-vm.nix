{
  warashi.chelly-vm = {
    enable = true;
    ownerUid = 1000;
    # 秘密鍵は本人の ~/.ssh/chelly-vm。hosts/hestia/homes/chelly.nix の remote.identity と対。
    authorizedKeys = [
      "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAINOGyCxmjFL6+imx+jKueQrItNbKqWsjXjh3TFkUXJps chelly-vm"
    ];
    # 同時に動かす 3〜4 個の agent の --memory の合計より小さく、host の n8n・alloy・ビルドの分を残す。
    mem = 16384;
    vcpu = 10;
    diskSize = 150 * 1024;
    uplink = "enp3s0";
  };
}
