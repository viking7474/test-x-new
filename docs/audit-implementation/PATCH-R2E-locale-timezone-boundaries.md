# R2E — Locale/timezone: typed input, one-read projection và fallback

Ngày 2026-12-01; HEAD `cd5899e` + working tree R2C/R2D được giữ nguyên. Tiếp tục R2-01/R2-03; [closure status](AUDIT-CLOSURE-STATUS-2026-12-01.md) vẫn PARTIAL / release NOT_READY. Đã đọc toàn `LocaleTimeZoneHooks.x`, projection module và các static/native contracts liên quan trước khi sửa. Không phải xác nhận audit toàn repository hoàn tất.

## 1. Findings và thay đổi

| ID / severity / certainty | Vị trí / tác động / reproduction | Sửa cụ thể |
|---|---|---|
| R2E-01 / High / confirmed source bug | `LTZTargetRegionEnabled`, `LTZTimeSpoofingMode`, `LTZEffectiveTimeZoneName`: plist có NSArray/NSDictionary tại scalar field sẽ nhận `boolValue`/`integerValue`, gây unrecognized selector từ hook. Fixture dùng collection/null và string/number vectors; native execution pending. | Chỉ convert NSNumber/NSString; giữ conversion cũ cho các kiểu hợp lệ, range mode 0–2 và false/mode-0 fallback. Converter/provider exception được containment ở preparation boundary. |
| R2E-02 / Medium / confirmed contract bug, downstream crash potential | `LTZPinnedPreferredLanguages`: chỉ kiểm NSArray/count, nên NSLocale/CFLocale có thể trả array chứa NSNumber, dictionary hoặc empty string, trái kiểu `NSArray<NSString *>`. | Validate mọi phần tử là nonempty NSString, reject cả list khi invalid; không filter/reorder/copy/normalize list hợp lệ. Bundle projection giữ locale-component fallback qua existing module khi list invalid. |
| R2E-03 / Medium / potential factory failure | `CFLocaleCopyCurrent`, `CFTimeZoneCopySystem/Default`: branch override trả thẳng kết quả CF Create, kể cả NULL; original bị bỏ qua khi factory không tạo được object. | Shared CF preparation trả Create/Copy-owned result hoặc NULL; hook chỉ bỏ original khi có result. NULL/optional preparation exception gọi original đúng một lần. Native original cũng có thể fail; không hứa luôn có object. |
| R2E-04 / Medium correctness + performance / source-confirmed repeated reads, race potential | Các locale/timezone getters gate và payload dùng nhiều live reads. Active bundle/localtime-family có ba reads; cập nhật giữa chúng có thể ghép enablement/mode từ A với payload B. Unscoped bundle vẫn eagerly đọc hai payload files. | Một dictionary local trong mỗi `LTZProject` / `LTZCopyCFProjection`; mọi field helper nhận dictionary đó. TZ setter nhận đúng name đã admitted, không scope/read lại. Unscoped preparation bỏ qua read. Không cache cross-call hay hứa source lease/snapshot consistency. |
| R2E-05 / Medium / potential reentry/exception lifetime gap | Optional scope/converter/factory có thể reenter hoặc throw; C hook reset flag sau original thay vì finally, nên throwing downstream hook có thể để guard bật mãi. | Thread-local preparation guard trước scope/read/factory; nested getter giữ original. Named roots/finally trong scope, read, typed helpers/preparation; native call nằm ngoài optional catch. `localtime`, `localtime_r`, canonical `setlocale` restore guard trong finally, giữ propagation của native exception. |
| R2E-06 / High / potential self-deadlock, controlled reproducer | Ctor/notification `LTZApplyProcessTimeZone` giữ nonrecursive TZ lock rồi gọi setenv/tzset khi C guard chưa bật. Nếu callback/interposition đi vào hooked localtime, nó có thể chạy apply lần nữa và chờ chính lock. First getenv capture cũng có thể gặp dispatch_once reentry qua cùng route. Không khẳng định Apple tzset ở mọi iOS thực sự gọi exported localtime. | Capture/mutation giữ C guard và restore inherited value; callback libc bypass projection, không lấy lại lock. Mutation lock có finally unlock. Native fixture inject reentry từ getenv/tzset, thay vì giả lập đó là actual Apple implementation. |

Các thay đổi đều trong `TLinkIOSTweak/LocaleTimeZoneHooks.x`. Helpers static/enum mới không tạo public API, class hooks hay selector mới. `LTZShouldApply` giữ bundle/process/options policy, thêm cleanup. `%ctor`, capability/scope admission, `%init`, observer names/queue và JavaScript base/config/controller association được giữ; installer chỉ gọi shared typed name preparation. Web-active predicate dùng cùng preparation.

## 2. Behavior được bảo vệ

- Live `/var/mobile/Library/Preferences/com.weaponx.securitySettings.plist` vẫn là nguồn duy nhất cho LTZ ở **cả rootful và RootHide**; không thêm defaults fallback hoặc tự chuyển sang captured runtime authority. Missing/invalid root/no enabled projection dùng native result. Khác với shared R2C reader, LTZ không có valid-missing-key defaults compatibility.
- Bool/string conversions, mode integer conversion/range, exact locale/name/language values và list order/identity của input hợp lệ được giữ. Chỉ kiểm type/nonempty, không tự validate toàn bộ BCP-47 grammar, trim hay canonicalize mọi input.
- Mode 1: IP name missing/empty/wrong type mới dùng pinned name; nonempty unknown IP zone không mở fallback mới. Mode 2 không dùng IP/pinned fallback. Mode 0 không override.
- ObjC getters vẫn gọi original một lần trước projection; nil preparation giữ đúng original object. CF originals chỉ gọi một lần trên fallback, không gọi khi có owned override. Language CF result giữ +1 cho caller release.
- Pure query/explicit request/unknown category của setlocale giữ nguyên args và không cần settings I/O. Environment request `setlocale(category, "")` vẫn thử canonical locale rồi thử nguyên empty request khi canonical unavailable; không coi canonical failure là thành công. Native exception không bị biến thành fallback thành công.
- Localtime static-buffer và localtime_r caller-buffer/raw arguments giữ nguyên. TZ vẫn reassert trước eligible localtime-family calls, kể cả khi app đổi TZ giữa notifications; không cache/bỏ tzset hay đổi policy này để có số performance đẹp. Disabled getter không tự restore environment; ctor/notification wrapper vẫn restore original TZ như cũ.
- Original TZ capture của ctor/notification vẫn diễn ra trước scope/provider work. Process-lifetime strdup giữ như cũ. Setter mới giữ explicit precise-lifetime NSString owner cho borrowed UTF8 bytes qua C calls; không khẳng định code cũ đã có UAF từ API inner-pointer này.

## 3. Relative cost từ source, không benchmark

| Flow | Reads cũ → mới trên branch tương ứng |
|---|---|
| Enabled NSLocale / CFLocale / ObjC và CF timezone getters | 2 → 1 |
| Enabled bundle preferredLocalizations | 3 → 1 |
| Unscoped bundle preferredLocalizations | 2 → 0 |
| Valid active localtime / localtime_r, gồm reassert apply | 3 → 1 |
| Eligible setlocale environment request | 2 → 1 |
| Scoped setlocale query / explicit / unsupported category | 1 → 0 |
| Notification/constructor hoặc Web name preparation | 1 → 1 |

Đây là static call-flow counts cho LTZ settings read, không đếm I/O nội bộ scope/Foundation, không phải syscall/latency benchmark. Loại bỏ repeated decode có expected **moderate relative saving** trên affected active path, actual frequency/CPU/latency chưa đo. Mỗi enabled getter vẫn synchronous file I/O và timezone factories; không tuyên bố hot path đã rẻ. Full language-list validation thêm O(n) checks; cost thấp với list thông thường nhưng không có new hard limit. Không tạo policy object/cache, timer, queue hop hoặc logging mới trên mỗi getter.

## 4. Regression và verification

New `scripts/test_locale_timezone_boundaries.py --native` + `tests/PXLocaleTimeZoneBoundaryTests.m` extract nguyên preparation region (12 helpers), **14 Logos hook bodies** và Web-active predicate. Chỉ namespace-substitute scope/process/file/CF-factory/environment dependencies và `%orig` dispatch/signatures. Link **real Foundation/CoreFoundation** + actual `PXLocaleRuntimeProjection.m`. Scope, dictionary-read backend, native-call spies và process environment là controlled facades; không ghi user preferences hoặc đổi TZ thật của test process. Actual Logos preprocessing, installed hooks, Apple-internal reentry và device transport không được mô phỏng thành pass.

Matrix enroll trong CI/release: rootful/RootHide × plain ARC/ARC exception cleanup tại `-O0`, bốn compile/run pairs. Cases bao gồm valid/legacy/malformed values; whole-list rejection/native identity; one-read counters và provider replacement sau capture; mode-specific fallback; original counts/CF +1 release; NULL/throwing CF factory; provider/converter/factory reentry; inherited guards; native vs optional exceptions; libc buffer/args/setlocale request parity; no-read bypass; capture/TZ mutation reentry/lock release; selected scope/scalar/CF pool-drain lifetime. Weak ownership probe có riêng autoreleasepool trước caller release để không tự giữ object bởi weak-load temporary.

Local Windows: **81/82 Python + 4/4 Node**, source/RootHide static-package gates; CHECK arity, exact fragment/recipe capture, **20 negative source controls**, preservation và diff checks. Keychain migration giữ baseline Git Bash `/c/Users/ADMIN` permission failure. Chưa compile/run native/Foundation/Logos/Theos; matrix mới và actual package build cần macOS CI xác nhận. Không có device/performance sign-off mới.

## 5. Chưa đóng / disposition

- **LTZ captured authority trên RootHide vẫn OPEN.** Shared R2C/R2D captured readers không làm live-only LTZ trở thành snapshot reader. Cần chốt per-operation scope/security authority/notification refresh contract và thêm injected-process tests trước chuyển nguồn. Không coi live authority hiện tại là đã đáp ứng guarantee captured toàn app.
- Raw file reader không có new size bound, descriptor identity/TOCTOU guarantees hoặc source capture lease. One parsed dictionary không tạo transaction với source writers, cfprefsd hoặc scope state. Custom mutable provider graph vẫn ngoài immutable snapshot guarantee.
- Process-global TZ lock chỉ serialize các mutations của tweak, không serialize external app/library writers hoặc mọi libc read. Multiple notification jobs vẫn có thể apply out of order; chưa coalesce/version them. C guard ngăn own reentry, không giải quyết mọi global TZ interaction/deadlock với lock bên ngoài.
- Existing original-TZ strdup allocation failure và process-lifetime allocation policy giữ nguyên; chưa thêm allocation-failure recovery. WK config scripts vẫn có thể tích lũy theo changes; main-thread ownership/updates cho WebKit/controller và actual device behavior cần cohort riêng. Không tuyên bố module hết mọi finding.
- Không sửa source writers/publisher/mirrors, RootHide synchronous cold bootstrap/AIDA64 fix, ElleKit/package/ARCHS, deferred movement hoặc Backup/Restore roadmap. Manifest chỉ thêm reader evidence, giữ **19 sources / 25 writer records**, statuses và `4C.2H5S-partial`.

Đóng implementation gaps R2E-01–06 trong phạm vi trên, native validation pending. R2-01/R2-02/R2-03 và R3/R4 vẫn mở; release NOT_READY.
