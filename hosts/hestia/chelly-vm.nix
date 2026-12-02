{
  warashi.chelly-vm = {
    ownerUid = 1000;
    # 同時に動かす 3〜4 個の agent の --memory の合計より小さく、host の n8n・alloy・ビルドの分を残す。
    mem = 16384;
    vcpu = 10;
    diskSize = 150 * 1024;
    uplink = "enp3s0";
  };
}
