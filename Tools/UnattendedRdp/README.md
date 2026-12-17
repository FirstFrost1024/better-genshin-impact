# BetterGI 独立 RDP 无人值守调度

这套工具在已经配置好 Windows 多会话 RDP 环境的个人电脑上运行。它负责让一份 BetterGI Release 安装中的每日调度组在专用 Windows 用户会话内执行，并将批次状态、采集记录和异常发送至现有 QQ 通知渠道。

## 前提条件

- Windows PowerShell 5.1、管理员权限、已安装的 BetterGI Release（初始验证版本为 0.68.0）。
- 本机远程桌面已支持独立并发会话，且本机回环连接 `127.0.0.2` 正常可用。此工具不安装或修改 RDPWrap。
- 控制台用户默认 `jerry`，专用挂机用户默认 `BGI`，后者为独立的本地管理员账户。
- 使用微软 Sysinternals Autologon 设置控制台账户的自动登录；以控制台用户在 Windows 凭据管理器中保存 `TERMSRV/127.0.0.2` 的 BGI 登录凭据，并先手动建立一次连接、按需确认服务器身份。账户密码和游戏登录信息不属于仓库内容。
- BGI 游戏账号已在专用远程会话中完成首次登录。第一次打开游戏时的用户协议、隐私政策或账号验证需要由用户确认。
- 在 BetterGI 的通知设置中启用并配置 QQ 机器人。安装脚本不会创建或修改机器人凭据。

## 安装和升级后修复

从仓库根目录，在控制台用户的管理员 PowerShell 中运行：

```powershell
# 只读预览
.\Tools\UnattendedRdp\Install-UnattendedRdp.ps1

# 确认配置后部署。专用 BGI 用户须已经登录，才能应用其影子控制策略。
.\Tools\UnattendedRdp\Install-UnattendedRdp.ps1 -Apply -EnableBgiShadowControl -StartSessionNow
```

默认 BetterGI 路径是 `C:\Program Files\BetterGI`。路径或本地用户名不同时，提供 `-BetterGiRoot`、`-ConsoleUser`、`-WorkerUser` 参数。仅在需要 BGI 无确认影子控制时指定 `-EnableBgiShadowControl`，它只设置 BGI 用户注册表的 Shadow 策略。 `-StartSessionNow` 仅建立 RDP 连接，不运行游戏任务。

如果其他 Windows 账号影响自动登录，可按微软建议在本地组策略编辑器中将部署目录内的 `Restore-AutologonAccount.cmd` 添加为计算机关机脚本，脚本参数填控制台用户名（默认 `jerry`）。它在自动登录开启时恢复用户名和本机名，尊重手动禁用自动登录的设置。Autologon 的密码仍由用户在微软工具窗口中自行设置。

安装程序将可执行脚本放入 `C:\ProgramData\BetterGI-RdpScheduler`，由 SYSTEM 和管理员拥有写权限。原任务定义备份到该目录的 `OriginalTasks`，重复安装修复同名任务，而不是添加重复触发器。正在执行的游戏批次结束后再部署。已保存的任务组配置、机器人设置和登录凭据继续由 Release 及 Windows 管理。

### 一次性测试

在确认测试时间后重新部署或使用安装脚本更新测试任务，例如：

```powershell
.\Tools\UnattendedRdp\Install-UnattendedRdp.ps1 -Apply -TestAt (Get-Date).AddMinutes(3)
```

这会安排一次名为 **便携轴承** 的配置组测试。省略 `-TestAt` 时保留现有测试触发器；没有测试任务时只创建手动入口。需要测试其他配置组时可调整工作脚本中的 Test 匹配名称。

## 运行逻辑

| 计划任务 | 执行时间 | 作用 |
|---|---|---|
| BetterGI-RDP-SessionInit | 开机后 20 秒 | SYSTEM 等待控制台用户登录并建立专用 RDP 会话 |
| BetterGI-RDP-Connect | 按需 | 在控制台用户的桌面连接 127.0.0.2，使用 1920×1080 |
| BetterGI-每日早进行 | 每日 04:10 | SYSTEM 找到专用 RDP 会话并下发 Morning 工作任务 |
| BetterGI-每日晚进行 | 每日 22:00 | SYSTEM 下发 Evening 工作任务 |
| BetterGI-一次测试-便携轴承 | 指定时间 | SYSTEM 下发 Test 工作任务 |
| BetterGI-RDP-Worker-* | 按需 | 通过指定的 BGI 交互会话执行实际任务 |

每日任务按文件名前缀动态匹配，`每日早进行#1`、`每日早进行#2`、`每日早进行#10` 按数字升序，未编号组排最后，同号和未编号组按配置 Index 排序。晚间任务同理。全部批次串行执行，前一个批次仍在运行时等待。

工作任务使用对应 Release 的 `--startGroups` 命令行入口，正常关闭本会话中已运行的 BetterGI，在执行后正常退出软件。配置组仅重命名文件导致内部 name 不一致时，会在软件关闭后同步名称并备份旧 JSON。共享同一安装路径的其他 BetterGI 实例尚在运行时中止本次启动，防止配置和软件的单实例状态冲突。

由本次开机标识及 WTS Session ID 绑定专用 BGI 会话，运行期间即使同名用户通过其他 RDP 连接建立了第二个会话，调度器仍继续监控原来的会话。连接丢失后尝试恢复原会话。通过桌面 **BGI 挂机监控** 快捷方式进行影子控制，实际会话 ID 会动态变化。在部分系统版本或 RDP 配置下，首次影子控制仍可能需要手动确认。

## 日志与采集统计

- 控制器日志：`C:\ProgramData\BetterGI-RdpScheduler\rdp-*.log`
- 工作任务日志：Release 的 `User\ScheduledGroups\scheduled-*.log`，包括本次触发、启动、各组起止时间、耗时、错误、材料拾取明细及 QQ 批次通知状态。
- 原生 BGI 配置组通知保持使用现有通知配置。批次开始、结束、异常及等待游戏主界面超过 5 分钟的情况通过 QQ 提醒，通知故障不会终止游戏任务。
- 拾取统计使用本次 BGI 进程和各配置组运行时间范围的自动拾取日志以及游戏物品目录（0.68.0 对应 `Assets\Model\ItemV2\item.csv`），统计材料、食物、养成道具，排除普通交互。总体是可识别的拾取记录次数，不能等同于精确背包增量。

## 验证与版本兼容

先运行预览确认安装路径、登录条件、凭据和账户：

```powershell
.\Tools\UnattendedRdp\Invoke-RdpSchedule.ps1 -Batch ConnectOnly -Preview
.\Tools\UnattendedRdp\Run-ScheduledGroups.ps1 -Batch Morning -Preview
.\Tools\UnattendedRdp\Run-ScheduledGroups.ps1 -Batch Evening -Preview
```

每次更新 BetterGI 后先检查目标版本是否继续支持 `--startGroups`、配置组结构及日志格式，再根据需要恢复脚本。完整的 Agent 指令见 [复现提示词](复现提示词.md)。

参考： [Microsoft Autologon](https://learn.microsoft.com/en-us/sysinternals/downloads/autologon)、[任务计划程序 RunEx](https://learn.microsoft.com/en-us/windows/win32/taskschd/registeredtask-runex)、[mstsc 影子会话](https://learn.microsoft.com/en-us/windows-server/administration/windows-commands/mstsc)。

## Home Assistant 统一调度和完成联动

配套 HA 仓库 [FirstFrost1024/HomeAssistant / power-manage](https://github.com/FirstFrost1024/HomeAssistant/tree/power-manage) 中的 `docs/BGI_POWER.md` 提供 HA 面板及通信约定。原 Windows 计划默认仍可运行，只有显式迁移后由 HA 接管。

### 安装与凭据

在无任何 BGI 批次运行或等待时，先从控制台用户的管理员 PowerShell 执行以下命令。HA 端必须先加载 `bgi_power` 集成。

```powershell
.\Tools\UnattendedRdp\Install-UnattendedRdp.ps1 -Apply
.\Tools\UnattendedRdp\Configure-HomeAssistant.ps1 -Url https://<HA地址>
```

配置脚本隐藏输入专用 HA 管理员长期访问令牌，使用 Windows DPAPI LocalMachine 加密，配置 ACL 限 SYSTEM 和管理员。仅在可信隔离局域网使用 HTTP 时显式指定 `-AllowHttp`。不得把 `home-assistant.local.json`、令牌或密码提交到仓库。默认模拟模式，不执行 HA 下发的实际游戏任务或收尾动作。

隔离模拟验收通过、用户确认真实测试时间后，再运行相同配置命令加 `-EnableActions`。随后迁移统一调度（先确保无现有任务运行）：

```powershell
.\Tools\UnattendedRdp\Install-UnattendedRdp.ps1 -Apply -UseHomeAssistantScheduler
```

这将停用原每日早、晚和一次测试触发器，保留 `BetterGI-RDP-SessionInit` 与专用连接任务，安装 `BetterGI-RDP-Worker-Group` 和 SYSTEM 的 `BetterGI-HA-Agent`。Agent 每 5 秒同步本地配置组和当前状态、领取 HA 队列任务，保存领取 ID 后启动 `Invoke-RdpSchedule.ps1`。HA 重启、网络响应丢失不会生成新的同批次 ID，Windows 启动记录不明时报告失败。先在 HA 确认配置组、状态及更新时间，再开启统一调度和所需每日计划。

Agent 管理模式中升级脚本，先在 HA 关闭统一调度，等待已领取工作结束，停止空闲 Agent 再重新安装。回退时停止并禁用空闲 `BetterGI-HA-Agent`，运行 `Install-UnattendedRdp.ps1 -Apply` 并检查恢复早晚触发器。开机初始化任务始终保留。

### 批次反馈和收尾

控制器用一个 UUID 关联工作任务、进度文件和结果文件。工作任务正常确认全部组、采集材料、写日志及 QQ 结束通知、退出程序后，控制器读取本次结果，再检查本机任务与 HA 队列。只有正常完成且材料统计、QQ 结束通知成功才允许收尾。组阶段及脚本启动进度通过 HA Agent 同步。HA 面板两独立开关分别决定是否注销本次 BGI RDP 会话与请求已有 Windows 正常关机。

注销前使用记录的 WTS Session ID 和账户再次校验，先停止专用于 BGI 的连接任务，仅注销当前 BGI 会话。其他 Windows 用户保留；默认其他账户的登录会话（包括 jerry 自动登录的控制台和断开的会话）会阻止自动关机。用户明确允许 jerry 会话随正常关机结束时，配置脚本增加 `-AllowControllerShutdown`，仅豁免本机 jerry 账户；其他账户仍保护。断开的专用 BGI 会话在没有 BGI 工作任务或进程时允许随整机正常关机，额外活动 BGI 会话仍阻止关机。HA 在实际关机判定前还通过既有 SSH 通道调用固定只读 `Test-BgiShutdownReady.ps1`。会话身份、任务队列、网络接口或开关状态检查失败时停止后续操作，使用现有日志、QQ 提醒。若许可动作已执行后网络断开，结果可能未知，禁止自动重试注销或关机。

实机测试前须确认测试时间，模拟模式、Windows PowerShell 语法检查及只读 WTS/SSH 检查可以先执行。当前用户环境采用 BGI 固定账号，HA 最终关机检查也只认可此账号。运行数据 `ha-agent-state.json`、`progress-*.json`、`result-*.json`、控制器日志等保存在部署目录，不提交 Git。
