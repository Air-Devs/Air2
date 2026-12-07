# Phase 2 收尾：把自研链的建 VM 切到 `A2JvmHost`

> 这份操作单只有一个目的：**有设备的那一趟，十几分钟做完，不现场想。**
> 前置条件不满足就别开始 —— 半切换是这件事最坏的中间态。

---

## 一、前置条件（两条，缺一不可）

| # | 条件 | 怎么确认 |
|---|---|---|
| 1 | B1 的 120 秒基线已录 | `docs/BASELINE.md` 里 B1 的 `stable=` 不是 42s；`python3 scripts/check_baseline_log.py …` 退出码 0 |
| 2 | CI 绿，且 `A2JvmHostNative` 已装配 | `A2AppDelegate.m:141` 有 `[A2JvmHostNative install];` |

第 1 条不是形式主义：切换后唯一的判据就是「与这份基线逐行一致」。没有基线，
「好像没坏」只是感觉。

---

## 二、改哪一行

文件：`Air2/Bridge/A2LaunchRunner.m`
锚点（不要用行号，会漂）：`int rc = a2_launch_jvm_with_argv((int)count, cargv, input);`

**改前**

```objc
int rc = a2_launch_jvm_with_argv((int)count, cargv, input);

free(cargv);
[A2Log log:@"[A2-LAUNCH] a2_launch_jvm_with_argv 返回 rc=%d", rc];
return rc;
```

**改后**

```objc
// ★O1：建 VM 的唯一入口是 A2JvmHost★。这里仍由本函数组 argv（自研语义不变），
//   只把「调 native」这一步交出去 —— 换入口，不换命令行。
//   ★必须带 nativeInput★：R4 靠它注入 -Duser.dir / -Duser.home / -Djava.io.tmpdir
//   （真机 B1 的 45 条 options 里第 41/42/43 条）。传 NULL 不报错，只会让存档写到别处。
NSError *hostError = nil;
A2JvmLaunchOutcome outcome =
    [A2JvmHost launchWithArgv:cargv count:(int)count
                 threadPolicy:A2JvmThreadPolicyDedicated
                  nativeInput:&input
                        error:&hostError];

// 返回码映射（-1..-14 已被 native 占用，见 Natives/Context/a2_launch.h）：
//   0   = 成功
//   -15 = 本进程已建过 VM（不是失败，UI 应引导重启）
//   -16 = 失败（原因看 hostError）
int rc = 0;
if (outcome == A2JvmLaunchOutcomeAlreadyCreated) rc = -15;
else if (outcome != A2JvmLaunchOutcomeOK) rc = -16;

free(cargv);
// ★保留原锚点★：docs/BASELINE.md 与 check_baseline_log.py 都按
// `a2_launch_jvm_with_argv 返回 rc=0` 判建 VM 成功，改措辞会让两边同时失效。
[A2Log log:@"[A2-LAUNCH] a2_launch_jvm_with_argv 返回 rc=%d（outcome=%d%@）",
 rc, (int)outcome,
 hostError ? [NSString stringWithFormat:@" err=%@", hostError.localizedDescription] : @""];
return rc;
```

同时删掉 `A2JvmHost` 的头文件 import（若还没有）：

```objc
#import "A2JvmHost.h"
```

---

## 三、必须同时做的两件事

1. **删掉 lint 的基线豁免**：`scripts/verify_backend_boundary.py` 的
   `JVM_ENTRY_BASELINE` 里登记着 `A2LaunchRunner.m` 这一处。
   切换后它不再直接调用，**这一行必须删** —— 留着等于给自己开永久后门。
2. **`docs/BASELINE.md` §4.3 的锚点表**：第 2 行「`a2_launch_jvm_with_argv 返回 rc=`」
   的语义从「native 的返回码」变成「host 的 outcome 映射」，补一句说明。

---

## 四、验证（同一趟真机，按顺序）

```bash
# 1) 启动一次 26.2 + metallum + java-25，进世界，等满 120 秒
# 2) 取日志，先跑判据
python3 scripts/check_baseline_log.py lastlog.txt --baseline B1 \
    --argv-archive docs/baseline/B1-2026-12-05-argv.txt
```

期望：

| 检查 | 期望 |
|---|---|
| `check_baseline_log.py` 退出码 | 0（8 项全 PASS） |
| `argv 与存档逐条对比` | **45 条逐字相同** —— 这是「换入口没换命令行」的唯一硬证据 |
| `建 VM 线程=大栈(8MB)` | 仍在（`Dedicated` 策略兑现） |
| `返回 rc=0（outcome=0` | 有 |

任何一条不符 ⇒ 先 `git revert` 这一个提交，再分析。**不要**在切换提交上继续修补：
那会让「是切换引入的，还是修补引入的」再也分不清。

---

## 五、回滚

切换是一个独立提交，`git revert <sha>` 即回到切换前。没有数据迁移、没有格式变更，
回滚不需要清缓存。

---

## 六、切完之后还剩什么

- Pojav 侧仍走 `JLI_Launch`（`JavaLauncher.m`），它的「已建过」判断在 B-3 才改成
  `A2JvmHost.jvmAlreadyCreated`；
- 在 B-3 落地前，**不要**让两个后端在同一次进程里先后启动 —— `A2JvmHost` 已能拦住
  第二次建 VM（返回 `AlreadyCreated`），但 Pojav 的 `JLI_Launch` 绕过了 host，
  所以那条路仍会撞 `JNI_EEXIST`。这一点写进 Phase 5 的验收项。

- **入口按 Java 版本分流（2026-12-07 合入主线后新增，B-3 接线前必读）**：
  合并 `cace9bd` 后，`a2_launch.m` 的入口选择变为「`java-8` → JLI；现代 JRE
  (17/21/25) → JNI」，由 `a2_launch_java_home_is_java8()` + 偏好键 `A2ForceJNIPath`
  决定，二者都在 native 内部。对两条基线的影响：
  - **B1（26.2 + java-25，自研）**：`java8=NO` ⇒ JNI，与切换前的基线**完全一致**，
    45 条 argv 不受影响。
  - **B2（1.20.1 + java-21，Pojav 期望 JLI）**：`java8=NO` ⇒ 默认 JNI。若 B-3 让
    Pojav 经统一入口启动，**会从 JLI 变成 JNI** —— 21 上虽不会像 8 那样卡死，但
    参数/线程语义可能与 Pojav 预期不符。**B-3 必须让 Pojav 显式要求 JLI**
    （`A2ForceJNIPath=NO`，或在 request/policy 里加「强制 JLI」字段），不得依赖默认值。
  - 当前 Phase 3 未接线，Pojav 仍走自己的 `pJLI_Launch`，**这条不影响现有行为**，
    仅登记为接线时的硬约束。
