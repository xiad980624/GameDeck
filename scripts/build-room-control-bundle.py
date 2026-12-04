"""Build the Windows control bundle from an explicit, untracked machine config."""

import argparse
import hashlib
import json
from pathlib import Path
import zipfile


SOURCE_FILES = (
    "RoomControl.Core.ps1",
    "RoomControl.ps1",
    "Enter-LivingRoom.cmd",
    "Return-To-Desk.cmd",
    "Recover-Monitor.cmd",
    "Sync-TV-State.cmd",
)

INSTRUCTIONS = """GameDeck 客厅一键控制

先把整个文件夹解压到 Windows 电脑，例如 F:\\GameDeck-Control。
不要直接在压缩包里运行，也不要只拿走某一个文件。
需要 Windows 10/11 自带的 Windows PowerShell 5.1；不需要安装 Python。
GameDeck 和 ControlMyMonitor 使用 config.local.json 中配置的现有程序。

第一次使用
1. 电视的“关机键设置”保持“智能音箱”。电脑开机并已登录。
2. 双击 Enter-LivingRoom.cmd。
3. 首次会询问电视当前状态：1 是智能音箱模式的黑屏，2 是已经亮屏。
   按实际状态选择。普通关机/断电不能选 1，请先用遥控器开机。
4. 顺序：启动或复用 GameDeck，必要时亮屏，切 HDMI 1，关闭指定主屏。

日常入口
Enter-LivingRoom.cmd   进入客厅
Return-To-Desk.cmd     返回书房：先开启主屏，再发电视电源键进入已配置的音箱模式
Recover-Monitor.cmd   只开启主屏，不操作电视，不关闭游戏
Sync-TV-State.cmd     按电视实际状态重新同步记录，不发送电视指令

电视状态
脚本记录的是它上次执行后的预期状态，不是电视实时读回。
连续点击“进入客厅”或“返回书房”不会重复发送电源键；同一时刻只执行一个操作。
如果你用原装遥控器/手机单独开关电视、电视断电，或者操作中断后提示状态未知，
先运行 Sync-TV-State.cmd，按当前实际画面同步。不要把普通关机当作音箱黑屏。
返回书房不会结束正在运行的 GameDeck 或游戏。

显示器
只向配置的物理显示器写 D6=4（关）或 D6=1（开）。
脚本不调用 Windows 显示模式切换，不更改复制/扩展、分辨率或刷新率。
更换视频接口或接线后，应重新确认 ControlMyMonitor 的物理显示器编号。
如果电视连接/发送失败，进入客厅流程会尝试恢复主屏。
网络写入成功不等于电视画面已经成功显示，首次整合仍需在实机观察。

范围
当前交付是电脑上的一键软件入口。实体 Wi-Fi 按钮/接收服务尚未接入。
电视普通关机后的 Wi-Fi 唤醒此前未成功，本方案依赖智能音箱模式。
音箱模式耗电量、长时间息屏后的可用性、Windows 整合流程尚需实机确认。
日志和状态保存在当前 Windows 用户的 LocalAppData\\GameDeck\\RoomControl 下。
config.local.json 是本机配置，不要上传到公开仓库。
"""


def build_bundle(config_path: Path, output_path: Path) -> None:
    source = Path(__file__).resolve().parent / "room-control"
    config = json.loads(config_path.read_text(encoding="utf-8-sig"))
    required = {
        "schemaVersion", "tvAddress", "tvPort", "tvSourceId", "monitorId",
        "controlMyMonitorPath", "gameDeckPath",
    }
    if set(config) != required or config["schemaVersion"] != 1:
        raise ValueError("Expected exactly the version 1 room-control configuration fields")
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
    args = parser.parse_args()
    build_bundle(args.config, args.output)
