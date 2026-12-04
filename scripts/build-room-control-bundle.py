"""Build the Windows control bundle from an explicit, untracked machine config."""

import argparse
import hashlib
import json
from pathlib import Path
import zipfile


SOURCE_FILES = (
    "RoomControl.Core.ps1",
    "RoomControl.Feedback.ps1",
    "RoomControl.Windows.ps1",
    "RoomControl.ps1",
    "Enter-LivingRoom.cmd",
    "Return-To-Desk.cmd",
    "Recover-Monitor.cmd",
    "Check-Status.cmd",
)

INSTRUCTIONS = """GameDeck 客厅控制 — 开发草稿，尚未测试

此版正在改为依据实际状态工作的状态机，不是可直接日常使用的成品。
电视屏幕和当前信源的实际反馈尚未接通。默认配置会阻止进入客厅，
不会盲发电源切换键或把网络连通当作电视亮屏。
仅在明确安排实机验证时使用此开发包；请勿沿用旧版的 Sync-TV-State。

文件准备
把整个文件夹解压到 Windows 电脑；不要直接在压缩包中运行。
使用 Windows PowerShell 5.1，GameDeck 和 ControlMyMonitor 路径来自本机配置。
不要把本机配置、反馈配对密钥或日志传到公开仓库。

入口
Enter-LivingRoom.cmd   请求客厅目标：电视亮屏、实际显示 HDMI 1、GameDeck 前台、主屏关闭
Return-To-Desk.cmd     请求书房目标：主屏开启、电视音箱黑屏；不结束游戏
Recover-Monitor.cmd   只恢复并读回主屏，不访问电视
Check-Status.cmd      读取设备实际状态，不发送控制指令；此入口会访问已配置的反馈服务

动作按实际状态补做。每个动作都需要后续读取确认；发送成功不算达成目标。
只有完整目标连续读到两次才返回 Converged；Blocked/Failed 都是未完成。
不同配置的并发操作也会被同一个本机用户锁拒绝。
日志只供诊断，下次操作不会拿日志里的状态当作设备当前状态。
电视切换键每次操作最多发送一次；结果不明时留下待确认指令，不自动重发。
之前的待确认指令需要真实反馈确认其目标，不能靠删除记录或手填状态解决。
进入客厅失败会尝试恢复主屏；恢复结果读不到时仍明确报告失败。
脚本不更改 Windows 复制/扩展、分辨率或刷新率。

电视反馈的开发边界
TCast 已确认的能力是发送控制指令，未找到本机可靠的屏幕/当前信源查询。
Http 反馈客户端代码已写入，但电视端/硬件反馈服务尚未实现、安装或验证。
kind=Unavailable、verified=false 是目前正确的默认值。
verified 表示经过实机对照的适配器能力，不代表电视上次开关状态。
端口可连、Android 可交互、上次 HDMI 编号或截屏发黑都不能直接代替真实状态。
不要仅修改 verified 来绕过这个缺口。

本轮没有运行自动测试、没有连接电视/显示器、没有生成实机验收结果。
实体 Wi-Fi 按钮接收服务尚未接入。
"""


def build_bundle(config_path: Path, output_path: Path, *, development: bool = False) -> None:
    if not development:
        raise ValueError("TV feedback is not implemented/verified; only explicit --development bundles are available")
    source = Path(__file__).resolve().parent / "room-control"
    config = json.loads(config_path.read_text(encoding="utf-8-sig"))
    required = {
        "schemaVersion", "tvAddress", "tvPort", "tvSourceId", "monitorId",
        "controlMyMonitorPath", "gameDeckPath", "tvFeedback",
    }
    if set(config) != required or config["schemaVersion"] != 2:
        raise ValueError("Expected exactly the version 2 room-control configuration fields")
    output_path.parent.mkdir(parents=True, exist_ok=True)
    with zipfile.ZipFile(output_path, "w", compression=zipfile.ZIP_DEFLATED) as bundle:
        for name in SOURCE_FILES:
            bundle.write(source / name, "GameDeck-Control/" + name)
        bundle.writestr("GameDeck-Control/config.local.json", json.dumps(config, ensure_ascii=False, indent=2).encode("utf-8-sig"))
        bundle.writestr("GameDeck-Control/使用说明.txt", INSTRUCTIONS.replace("\n", "\r\n").encode("utf-8-sig"))
    print(output_path.resolve())
    print("SHA256 " + hashlib.sha256(output_path.read_bytes()).hexdigest())


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--config", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--development", action="store_true", help="Explicitly package the untested development draft")
    args = parser.parse_args()
    build_bundle(args.config, args.output, development=args.development)
