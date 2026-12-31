# Platform matrix

All targets below are **planned**. The reference is Euv revision `95f70e78`,
`cli/src/platform/{fn,const}.rs`: 36 production targets plus two explicit
simulator variants. Names identify deployment environments, not Zig CPU triples.
This inventory tracks coverage goals. Inclusion does not establish that an
environment can execute Zig-generated native code or WebAssembly.

| Family | Target identifiers |
| --- | --- |
| Desktop | `macos`, `windows`, `linux` |
| Mobile | `android`, `ios`, `ipad` |
| Simulators | `ios-sim`, `ipad-sim` |
| Web | `web` |
| Terminal | `tui`, `cli` |
| HarmonyOS | `harmony`, `harmony-pc` |
| Wearables | `wearos`, `watchos`, `harmony-wearable`, `vela`, `vivo-watch`, `oppo-watch`, `garmin`, `zeppos`, `wearable` |
| MiniApps | `wechat`, `alipay`, `douyin`, `baidu`, `qq`, `kuaishou`, `jd`, `xhs`, `dingtalk`, `feishu`, `taobao`, `meituan`, `harmony-atomic` |
| QuickApps | `quickapp`, `quickapp-alliance`, `quickapp-huawei` |

## Integration by capability

Choose an adapter by the services it supplies. Keep target-specific imports
and SDK calls at that boundary. Use build-time selection for known backends
and runtime queries for properties that can change, such as scale and input
devices. Document the fallback or explicit unsupported result for each
missing capability.

| Environment | Establish before integration |
| --- | --- |
| Headless | Deterministic time, injected events, command or pixel capture |
| Native desktop and mobile | Window or surface lifetime, host callbacks, input and presentation |
| Browser | Available WebAssembly features, imports, callback scheduling and text input |
| Terminal | Cell metrics, character width, color, keyboard and output capabilities |
| Embedded and freestanding | Storage limits, clocks, wakeups, display access and required runtime symbols |
| Managed host | Permitted artifact formats, SDK bridge, lifecycle and packaging constraints |

These categories can overlap. For each adapter also record allocation limits,
thread availability, software or GPU presentation, filesystem and font access,
pointer and touch support, keyboard, IME and accessibility services.
Freestanding use is a design goal, not a verified deployment target.

## Verification

Track compilation, packaging and runtime verification separately. For each
backend record the SDK and host versions, artifact and launch command, then
exercise input, updates, output and teardown in the target environment.
Simulator evidence does not establish device support. Headless tests verify
shared semantics and do not count as a deployed platform.
