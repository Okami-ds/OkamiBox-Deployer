# DJI GUI 补丁：在设置里加「启动 OkamiBox」

## 做了什么

把 DJI 设置列表里**「认证信息」**那一项（switch 索引 28，`onPressRegulatory`）的点击行为，
从「打开法规子页面」改成执行：

```sh
systemctl start okamibox
```

这样不用 adb、不用电脑，在相机界面上点一下就进 OkamiBox。

## 为什么能这么改

`/usr/bin/dji_gui_on_disp0` 是 58.6 MB 的 aarch64 ELF（ET_DYN），**符号表完整、没 strip**：

```
.dynsym  1,031,304 B
.dynstr  1,527,467 B
.text    6,615,032 B
.rodata 46,569,639 B
```

42,968 个符号，类名/方法名/虚表全在，所以定位起来很直接。

设置页的 29 项由 `CameraCtrlCameraSettingPage_setItemDetail`（4820 字节）的一个 switch 分派，
跳转表在 `.rodata` 的 `0x224f1e0`（29 个 16-bit 相对偏移）：

```asm
cmp   w21, #0x1c          ; 索引 0..28
b.hi  <尾部：29/30/31 = debug mode / reboot / clear log>
adrp  x9, #0x224f000
add   x9, x9, #0x1e0
ldrh  w11, [x9, x8, lsl #1]
add   x10, x10, x11, lsl #2
br    x10
```

每一项只做四件事：

```asm
bl  WidgetsListItem_OnSetP2_Option      ; 选项样式
bl  WidgetsListItem_OnSetIconBitmap     ; 图标
bl  WidgetsListItem_OnSetMainString     ; 主文字
bl  WidgetsListItem_OnSetOnPressSlot    ; 点击回调
```

而 `0x451220` 是个 PLT 存根，直接跳到 `system()`：

```asm
onPressReboot   → 0x451220("reboot")
onPressClearLog → 0x451220("rm -rf /blackbox/;reboot")
```

所以「启动 OkamiBox」= `0x451220("systemctl start okamibox")`，只需要替换
`onPressRegulatory` 的函数体。

## 补丁内容（两处，共 82 字节）

| 文件 | 偏移 | 长度 | 内容 |
|---|---|---|---|
| `patch_str.bin` | `0xac8c2e` | 25 | `"systemctl start okamibox\0"`，写在 `.rodata` 的零填充空洞（该处有 234 字节全零） |
| `patch_code.bin` | `0x612220` | 60 | 覆盖 `onPressRegulatory` 整个函数体 |

```asm
0x00612220  bti  c                  ; ← 关键，见下节
0x00612224  adrp x0, #0xac8000      ; .rodata 页
0x00612228  add  x0, x0, #0xc2e     ; → 0xac8c2e
0x0061222c  b    #0x451220          ; system("systemctl start okamibox")
0x00612230  nop × 11
```

ELF 里 `.text` 和 `.rodata` 的 `sh_addr == sh_offset`（PIE 第一个 PT_LOAD 从 0 起），
所以**文件偏移 = 虚拟地址**，`dd` 能直接按 VA 定位。

## 血泪教训：必须有 `bti c`

第一版没加 `bti c`，点下去**一点反应都没有** —— 连 `okamibox.log` 里都没有一行记录，
说明 `system()` 根本没跑起来（不是启动了又退出）。

原因：`0x451220` 是 PLT 存根，末尾是 `br x17` —— **间接跳转**。
QCS8550 是 ARMv9（Cortex-A710/A510），启用 BTI（Branch Target Identification）时，
间接跳转的目标**必须**是 `bti c` / `bti j` / `bti jc` 这类 landing pad，
否则触发 BTI 异常。

对比两个现成的 handler 一眼就能看出来：

```
onPressRegulatory   首条 = paciasp     ← 直接调用（bl），不需要 landing pad
onPressReboot       首条 = bti c       ← 走 system()，所以有
```

加上 `bti c` 之后，第一次点就通了。

## 部署

```sh
adb push patch_str.bin patch_code.bin apply.sh /data/local/tmp/
adb shell 'sed -i "s/\r$//" /data/local/tmp/apply.sh; sh /data/local/tmp/apply.sh'
```

`apply.sh` 做的事：

1. 备份原件到 `/blackbox/okamibox/backup/dji_gui_on_disp0.orig`（放在 `/blackbox`，不占 rootfs）
2. `mount -o remount,rw /`
3. **复制一份副本** `/usr/bin/.dji_gui_new`
4. `dd` 把两个补丁写进**副本**
5. `chmod 755` + `mv -f` 原子替换（rename）
6. `sync` + `remount,ro` + `systemctl restart gui`

**为什么用「副本 + mv」而不是直接 dd**：

```
dd: can't open '/usr/bin/dji_gui_on_disp0': Text file busy
```

运行中的可执行文件被内核钉住（ETXTBSY），不允许原地写。`mv`（rename）只改目录项，
不受影响，而且是原子的。

## 回滚

```sh
adb shell 'cp /blackbox/okamibox/backup/dji_gui_on_disp0.orig /usr/bin/.r \
  && chmod 755 /usr/bin/.r && mount -o remount,rw / \
  && mv -f /usr/bin/.r /usr/bin/dji_gui_on_disp0 && sync \
  && mount -o remount,ro / && systemctl restart gui'
```

原始 md5：`2af58f5c204ae01b2ae288528cb81fe0`
打补丁后：`ae7dfaafe77e1e64026d21495e188f49`

## 已知限制：UI 文案改不了

那行字**不是明文**，是压缩资源：

```
字符串槽 0x393ce90 → 资源对象 0x38df6c0 → 数据指针 0x3565168，长度 387
内容: 06 04 00 00 00 29 00 b8 52 e4 85 01 22 06 94 1c 34 ...
```

这是 DJI 自己的字形/位图压缩编码，不是 UTF-8 也不是 UTF-16。要改字得逆向整套
资源编解码器，是另一个量级的工程。

**所以现状是：设置里那项还显示「认证信息」，点下去启动 OkamiBox。**

如果哪天要正经做，两条路：
- 逆向资源格式（可能几天到几周，取决于编码复杂度）
- 或者不做文案，改成在 OkamiBox 启动后提示「从 设置→认证信息 可以再进来」
