# Trạng thái và phạm vi chốt audit — 2026-12-01

Baseline đối soát: `c8d08d0` (gồm Patch 8H); working tree sạch trước Đợt 1. Tài liệu này là bảng trạng thái hiện hành của [plan audit](../IOS-tweak-audit-implementation-plan-2026-10.md). Các báo cáo patch và xác nhận build cũ là lịch sử bằng chứng, không tự động ký nghiệm thu candidate mới.

**Đợt 1: CLOSED_SCOPE. Đợt 2: IN_PROGRESS (R2A/R2B/R2C/R2D/R2E/R2F/R2G/R2H/R2I/R2J/R2K/R2L/R2M/R2N/R2O/R2P). Toàn chương trình: PARTIAL. Release gate: NOT_READY.** Đợt 1 chỉ sửa tài liệu, không sửa executable code, hook, build flags hoặc manifest enrollment.

## 1. Quy tắc ghi nhận tiến độ

| Trạng thái | Ý nghĩa |
|---|---|
| IMPLEMENTED | Có implementation trong repo cho boundary được nêu; không đồng nghĩa toàn subsystem đã đúng hoặc đã nghiệm thu. |
| PARTIAL | Còn guarantee/producer/reader trong phạm vi chưa được đóng. Phải chỉ rõ phần còn lại. |
| PENDING_EVIDENCE | Chưa có bằng chứng đủ gắn với commit/artifact/lane để ký gate này; không khẳng định test chưa từng chạy. |
| VERIFIED_DEVICE_LIMITED | Có xác nhận trên môi trường được ghi rõ, chỉ áp dụng cho artifact/thời điểm đó. |
| DEFERRED_COMPATIBILITY | Giữ legacy behavior; không quảng bá/nghiệm thu tính năng đó trong candidate này. Finding vẫn mở trong backlog. |
| CLOSED_SCOPE | Quyết định phạm vi đã chốt. Không đồng nghĩa implementation lỗi đã được sửa. |

Tách ba cột độc lập: code, CI/package và thiết bị. Commit tồn tại, source gate xanh, recipe capture hoặc thông báo chung “build pass” không thay thế log native/package của đúng lane. Không tính phần trăm hoàn thành bằng số patch, assertion hoặc số nguồn enrolled.

## 2. Bảng trạng thái triển khai

| Nhóm | Code / quyết định | Bằng chứng hiện có | Gate còn lại |
|---|---|---|---|
| Patch 1 — retire Keychain Bridge | IMPLEMENTED | [Patch 1](PATCH-1-keychain-bridge-retirement.md); có xác nhận build trong lịch sử | Package absence, fresh/upgrade/reinstall, legacy helper restore và runtime restart state của candidate: PENDING_EVIDENCE. |
| Patch 2 / 2B — task lifecycle, DNS/legacy transport | IMPLEMENTED cho các boundary đã mô tả | [Patch 2](PATCH-2-domain-task-lifecycle.md), [2B](PATCH-2B-domain-transport-boundaries.md); native fixtures đã nối CI | Đối chiếu log fixture và actual iOS session/delegate/traffic/cancellation trên candidate. |
| Patch 3 — concrete location delegates | IMPLEMENTED | [Patch 3](PATCH-3-concrete-location-delegates.md); không coi source test là runtime selector proof | Native ABI/inheritance/super/delegate cases và device parity. |
| Patch 4A — captured readers | PARTIAL theo scheme/consumer | [4A.1](PATCH-4A-1-runtime-reader-core.md), [4A.2](PATCH-4A-2-captured-runtime-consumers.md); RootHide dùng captured authority ở các consumer đã chuyển, rootful còn live readers có chủ đích | R2-01: chốt authority và guarantee từng consumer; không tự chuyển rootful sang authority khác trong Đợt 1. |
| Patch 4B — single publisher / distribution | IMPLEMENTED cho pipeline được mô tả; end-to-end acceptance còn mở | [4B](PATCH-4B-runtime-publisher.md): ownership, epoch/revision, structured result/retry | Latest native multi-process/fault logs và device container/permissions/revocation/convergence. |
| Patch 4C — source writers / lifecycle / Reset | PARTIAL | [Manifest](runtime-source-writers.json) vẫn `4C.2H5S-partial`; nhiều adapter đã enrolled | R2-01/R2-02: tám nhóm nguồn chưa enrolled toàn phần, lifecycle và publication boundaries. |
| Patch 5A–5E — iOS/UA/SystemVersion/App Version | IMPLEMENTED cho các boundary đã mô tả | [5A](PATCH-5A-ios-reporting-cache-and-policy.md), [5B](PATCH-5B-ua-policy-and-main-thread-sync.md), [5C](PATCH-5C-ua-adapter-delegation-and-request-fast-path.md), [5D](PATCH-5D-system-version-read-boundaries.md), [5E](PATCH-5E-app-version-source-and-dictionary-boundaries.md) | Native results đúng candidate; scope/toggle/profile, CF lifetime, UIKit/WebKit compatibility và profiling. |
| Patch 6 — location semantics / network timestamps / DNS defense | Các mục chính IMPLEMENTED; toàn manager chưa đóng | [6A](PATCH-6A-location-semantics-and-geocoder-dispatch.md), [H6W](PATCH-4C-2H6W-network-hook-signal-and-read-state.md), [2B](PATCH-2B-domain-transport-boundaries.md) | Active GPS/location parity và actual runtime class/ABI; không suy ra manager thread-safe toàn bộ. |
| Patch 7 — path movement | CLOSED_SCOPE: DEFERRED_COMPATIBILITY | [Quyết định 7A](PATCH-7A-movement-scope-decision.md); chưa tìm thấy activation caller ngoài implementation trong source đã tìm | Không sửa/retire trong candidate này; finding MVT-01…06 deferred, mở lại nếu có caller/evidence hoặc yêu cầu hỗ trợ. |
| Patch 8A–8H — registry/loader, Theme, logging, domain, Pasteboard, UserDefaults | IMPLEMENTED từng boundary; mục tiêu performance tổng thể PARTIAL | Báo cáo [8A](PATCH-8A-native-provider-registry-and-dispatch.md), [8B](PATCH-8B-native-installation-and-loader-boundaries.md), [8C](PATCH-8C-theme-cache-and-trait-boundaries.md), [8D](PATCH-8D-theme-enablement-packets.md), [8E](PATCH-8E-log-registry-and-diagnostic-boundaries.md), [8F](PATCH-8F-domain-matcher-and-settings-packets.md), [8G](PATCH-8G-pasteboard-native-boundaries-and-hook-surface.md), [8H](PATCH-8H-user-defaults-getter-and-traversal-boundaries.md) | Native/latest package/device evidence và R4 profiling. Không có benchmark đủ để ký performance improvement tổng thể. |
| RootHide cold bootstrap / dependency | Fix IMPLEMENTED; VERIFIED_DEVICE_LIMITED trong lịch sử | [Bootstrap](ROOTHIDE-cold-bootstrap-regression.md): user xác nhận iOS 15.8.8/AIDA64; [dependency](ROOTHIDE-package-injector-dependency.md) | Bảo toàn synchronous cold priming / ElleKit, nghiệm thu lại trên artifact mới. |
| Final release | NOT_READY | [Release checklist](../Phase-10-release-checklist.md) còn device/release-owner sign-off | R3 + R4 và các mục R2 chưa đóng; ghi commit, package hash và evidence trước khi ký. |

Patch 8H có trong baseline nhưng chưa có xác nhận native/package riêng cho `c8d08d0` được thu thập ở lượt đối soát này. Không truy vấn CI live hoặc tự suy diễn kết quả từ commit message.

## 3. Snapshot manifest và công việc Đợt 2

Manifest hiện có **19 nhóm nguồn: 11 enrolled, 7 partial, 1 external-or-legacy**. Có **25 writer records: 19 enrolled, 1 enrolled-for-update, 4 partial, 1 external**. Đây là kiểm kê contract, không phải thống kê bug hay tỷ lệ hoàn thành. Giữ nguyên manifest đến khi có code/evidence tương ứng.

| Nhóm nguồn chưa đóng | Trạng thái hiện tại | Phải chốt trong R2-01 / R2-02 |
|---|---|---|
| `activeSelection`, `legacySelection` | partial | Canonical/legacy pair cùng receipts, profile create/switch/delete/recovery và nơi đọc/ghi còn ngoài boundary. |
| `tlinkSettings` | partial | Cooperating source writes so với defaults/mirrors và reader precedence; partial group khác với adapter settings/scope đã enrolled. |
| `securitySettings` | partial | `security-store`, `security-direct`, legacy suite và `cfprefsd`: một authority rõ cho từng field/reader, không hứa private lock serialize external daemon. |
| `profileSettings` | external-or-legacy | `<profile>/settings.plist` không phải `WeaponX/settings.plist`; xác định compatibility input, không tự nhận đã migrate producer không tìm thấy. |
| `deviceIDs` | partial | Kiểm kê producer/repair/seed/migration còn lại và boundary capture/commit/publication của active consumers. |
| `networkSettings`, `carrierDetails` | partial | Tách adapter Network đã enrolled khỏi profile lifecycle/remaining producers; chốt consistency source tuple và legacy reads. |

Mỗi record còn mở phải kết thúc bằng một trong ba disposition có bằng chứng: **FIX + test**, **đã được code hiện tại bao phủ + evidence**, hoặc **giới hạn compatibility cụ thể, không mở rộng guarantee**. Chỉ đổi nhãn thành limitation không đủ để đóng một bug correctness/stability trong flow đang hỗ trợ. Nếu một guarantee của plan gốc được thu hẹp, ghi rõ vào quyết định phạm vi; không đánh dấu full Patch 4 complete.

## 4. Phạm vi candidate được chốt

Bắt buộc bảo vệ các flow hiện có: scoped/unscoped parity, rootful và RootHide package/injection, toggle/profile changes, version/identity/hardware reporting, domain cancellation/transport, active location/delegate/geocoder, Theme/Pasteboard/UserDefaults, profile create/switch/delete/Reset và publisher/source failure handling. Các lỗi High/Critical hoặc regression có bằng chứng trong các flow này phải được xử lý trước release.

Active GPS pinning, toggle, jitter/position variation và snapshot/location/sensor projections **vẫn trong phạm vi**. Việc hoãn path movement không cho phép bỏ qua bug ở active LocationSpoofingManager, source/cache/scope của nó. Legacy simulator là subsystem khác dùng chung manager; không xóa manager hoặc transportation settings để “retire movement”.

Giới hạn không tự mở rộng trong đợt chốt:

- Không thêm tính năng path movement, endpoint/IPC mới, schema mới, OS/process support mới hoặc micro-optimization không có evidence. Không đổi value/scope/source policy chỉ để refactor.
- Không hứa transaction bao mọi raw writer/`cfprefsd`, atomic update tất cả container mirrors, immediate revocation khi target lỗi I/O, power-loss durability, hoặc hot image unload. Các behavior/failure paths đang hỗ trợ vẫn phải được test; phát hiện stale enablement trái policy hoặc data loss không được miễn bằng dòng giới hạn này.
- Không yêu cầu xóa mọi synchronous I/O hay mọi allocation để release. R4 phải đo và chỉ sửa bottleneck/regression thực tế; cold work có lý do được giữ nếu có bằng chứng chấp nhận.
- [Backup/Restore Hardening](../backup-restore-hardening/STATUS.md) là chương trình riêng, hiện TASK-4.4 READY; không triển khai tiếp roadmap đó từ danh sách audit này. Existing helper/legacy restore acceptance vẫn là gate của package, không phải xác nhận toàn roadmap đã hoàn tất.
- Không merge/publish/deploy hoặc restart/terminate app trong phạm vi Đợt 1.

Phạm vi trên không phải tuyên bố “audit toàn bộ source đã hoàn tất”. Simulator deferred, những authority guarantees còn partial và các giới hạn đã nêu phải được giữ trong kết luận release.

## 5. Danh sách đóng việc có điểm kết thúc

| ID | Đợt / ưu tiên | Trạng thái | Deliverable và điều kiện đóng |
|---|---|---|---|
| R1-01 | 1 | CLOSED_SCOPE | Bảng trạng thái tách code/CI/device; sửa tóm tắt plan lỗi thời; liên kết bằng chứng và manifest counts. |
| R1-02 | 1 | CLOSED_SCOPE | Quyết định movement 7A, activation inventory, deferred findings và reopen triggers; giữ active location behavior. |
| R1-03 | 1 | CLOSED_SCOPE | Scope/exception và R2–R4 exit criteria rõ ràng; không hạ gate hoặc ghi pass thiếu evidence. |
| R2-01 | 2 / P1 | IN_PROGRESS — R2A/R2B/R2C/R2D/R2E/R2F/R2G/R2H/R2O | Authority/remaining writer-reader inventory cho tám nhóm nguồn ở mục 3; disposition từng entry, sửa gap có bằng chứng; cập nhật manifest chỉ sau verification. |
| R2-02 | 2 / P1 | IN_PROGRESS — R2A/R2B/R2H/R2I/R2J/R2K/R2L/R2M/R2N/R2O/R2P | Lifecycle/source-to-cache/publication còn mở trong flow đang hỗ trợ: create/switch/delete/Reset, failure/absence/reentry/newer-writer/partial distribution; mỗi finding có reproducer/evidence, patch khi cần và test. Không hứa whole Reset rollback hoặc recursive cleanup retry. |
| R2-03 | 2 / P1 | IN_PROGRESS — security/Web/cache/traversal/active-GPS callback/read/write/sensor cohort R2D/R2E/R2F/R2G/R2H/R2I/R2J/R2K/R2L/R2M/R2N/R2O/R2P | Tổng hợp open correctness/compatibility findings từ các báo cáo hiện có cho active hooks, gồm active GPS; gộp duplicates/superseded cases và đóng từng finding. Không coi mọi chữ “pending” lịch sử là một bug mới cần patch. |
| R3-01 | 3 / bắt buộc | PENDING_EVIDENCE | CI compiler/native suites và extracted-package gates của đúng commit ở cả hai scheme; lưu run/lane/log/skip reasons và artifact SHA-256. Fix lỗi thật, không bỏ assertions để xanh. |
| R3-02 | 3 / bắt buộc | PENDING_EVIDENCE | Device/package checklist, crash review, compatibility/scope parity và release-owner sign-off của đúng artifact. Mỗi failure phải có disposition; legacy bridge restart state ghi riêng. |
| R4-01 | 4 / bắt buộc cho mục tiêu performance | PENDING_EVIDENCE | Same-device/same-workload before/after: launch, scroll/layout, request burst, profile/scope changes, idle; CPU/allocations/memory/I/O/wakeups/callback latency. Ghi noise/limits; không dùng test duration làm app benchmark. |
| R4-02 | 4 / P2 khi evidence yêu cầu | NOT_STARTED | Chỉ tối ưu bottleneck R4-01 xác định, kiểm parity rồi đo lại; nếu không cần sửa, đóng bằng kết quả đo. Ký release sau R2/R3/R4 và checklist. |

Chỉ bổ sung việc vào vòng chốt khi có High/Critical trong flow hỗ trợ, regression/reproducer, test/package/device failure hoặc profiling evidence. Code smell và enhancement không chặn gate chuyển backlog riêng có lý do. Điều này ngăn việc nối patch vô hạn mà vẫn giữ correctness trước optimization.

## 6. Evidence CI / device phải thu thập

Hiện workflow `.github/workflows/build-ios-arm.yml` có rootful `ARCHS=arm64` và RootHide `ARCHS=arm64` với Debian architecture `iphoneos-arm64e`. **Tên Debian package không chứng minh Mach-O có slice arm64e.** Makefile rootful mặc định `arm64 arm64e` nhưng không đủ để kết luận workflow đã compile cả hai.

R3 phải ghi rõ slice thực tế và phạm vi phát hành. Nếu tuyên bố hỗ trợ binary arm64e thì phải bổ sung/thu thập CI tương ứng trước khi ký; Đợt 1 không sửa ARCHS hay packaging. Default deployment targets iOS 12 rootful / 15 RootHide cũng không chứng minh mọi iOS giữa các mốc đã pass trên thiết bị. `tests/phase10/release_matrix.json` là fixture model/spoof data, không phải danh sách thiết bị đã test.

| Lane / kiểm tra | Evidence tối thiểu | Trạng thái hiện hành |
|---|---|---|
| Rootful native/build/package | Commit, compiler/native log, actual slices, package metadata/contents/entitlements, hash | PENDING_EVIDENCE cho candidate hiện tại. |
| RootHide native/build/package | Như trên, thêm injector layout/ElleKit/dependency/root relocation | PENDING_EVIDENCE cho candidate hiện tại. |
| RootHide iOS 15.8.8 / AIDA64 | Exact artifact + OS/jailbreak/runtime, cold launch/injection, OFF/unscoped/native values, ON/profile switch | Có user-confirmed recovery lịch sử; candidate mới chưa ký. |
| Rootful device | Oldest advertised supported lane được chọn rõ, scope/toggles/profile/transport/location + install/upgrade/reinstall | PENDING_EVIDENCE; không tự điền OS/model chưa có. |
| iPhone/iPad, extension, SpringBoard minimal, WebKit | Scope parity/profile soak và supported flows theo release checklist; ghi môi trường thực tế | PENDING_EVIDENCE; không bỏ iPad sign-off đang có trong checklist. |
| Fresh/upgrade/reinstall, retired bridge, helper restore | Exact files/images/status, legacy `in_app` restore qua helper, controlled restart requirement | PENDING_EVIDENCE; file absence không phải unload proof. |

Không điền tên người ký, CI URL, package hash hoặc kết quả device giả định. Các trường trống là missing evidence có chủ đích, không phải pass.

## 7. Bằng chứng local và kết quả Đợt 1

Baseline gần nhất được ghi trong [8H](PATCH-8H-user-defaults-getter-and-traversal-boundaries.md): **77/78 Python, 4/4 Node**, P3 **84/84**, source hardening và RootHide static/package gates pass. Suite retirement còn Git Bash `/c/Users/ADMIN: Permission denied` trên Windows; không coi là product crash và không miễn macOS migration/package gate. Đây là kết quả trước Đợt 1, không phải full suite mới vừa chạy.

Đợt 1 kiểm tra reference/link/manifest consistency, movement activation inventory, production-byte preservation và `git diff --check`; chạy source hardening phù hợp thay đổi tài liệu. Không chạy lại full regression hay native chỉ vì sửa docs. Không đổi code, test suite, CI, source manifest hoặc backup roadmap status.

Kết quả Đợt 1: **PASS** 184 local Markdown links trong bốn tài liệu, manifest counts/status, bảo toàn nhật ký patch và source-only hardening; `git diff --check` sạch. Tracked diff và file mới chỉ là bốn tài liệu. Inventory tokens start/calculate/stop/update path và defaults index chỉ nằm trong manager `.h/.m`; `init` không tạo path timer. Không nâng evidence này thành proof không có dynamic caller.

Đợt 1 hoàn tất khi ba records R1 đóng và không có claim native/device/performance pass mới. Bước kế tiếp là R2-01–03; việc hoàn tất Đợt 1 không tự authorize publish hoặc ký release.


## 8. Đợt 2A — selection ACK / frozen pair (2026-12-01)

[Báo cáo R2A](PATCH-R2A-selection-admission-and-source-inventory.md) thêm initial writer/reader authority map cho tám nhóm nguồn và sửa hai khoảng trống: compatibility selection APIs trả ACK khi chỉ mới nested staging/defaults mirror trước outer commit; hai pair members serialize caller-owned mutable graph riêng nên có thể khác nhau. Hai APIs dùng standalone admission, input detach trước target/source callbacks, shared pair stage dùng cùng immutable record. Legacy wrappers/valid values/unknown plist fields/revision policy giữ nguyên.

Manifest chỉ bổ sung file/entry-point/boundary evidence cho profile-lifecycle, **không đổi statuses/counts/rollout**. R2-01/R2-02 vẫn IN_PROGRESS; các nguồn/defaults/cfprefsd/live-reader/archive/cache guarantees khác chưa đóng, R2-03 chưa complete. R1 phạm vi và movement decision giữ nguyên; đây không phải code retirement hoặc thay authority RootHide/rootful.

Local R2A: **78/79 Python + 4/4 Node**, source/RootHide static-package gates, 10 negative controls, extraction/CHECK, four compile/run recipe captures và diff checks pass; Keychain Windows failure giữ baseline. Native fixtures mới và existing profile/generation suites với helper mới chờ macOS CI. Không có performance benchmark hay device sign-off mới; thêm cold serialization được ghi rõ trong report.


## 9. Đợt 2B — live active-selection reader (2026-12-01)

[Báo cáo R2B](PATCH-R2B-active-selection-reader-authority.md) sửa discrepancy đã nêu ở R2A: PXActiveProfileID không còn đọc legacy chỉ vì canonical present nhưng invalid/unreadable. Chỉ ENOENT cho fallback; descriptor regular/bounded/no-follow/nonblocking read có cleanup, short-read/EINTR và observed identity checks; final canonical-absence probe bỏ legacy candidate nếu canonical vừa xuất hiện. Validator detach ID và reject NUL tường minh. Valid values/trim/legacy alias order, source paths và captured RootHide branch giữ nguyên; đây là failure-policy correction, không chuyển authority sang nguồn mới.

R2-01 đóng discrepancy cho PXPaths reader family ở mức source + enrolled tests, **không đóng mọi raw parser hoặc field enrollment**. Canonical/legacy notes trong manifest được cập nhật nhưng statuses/counts/H5S-partial giữ nguyên. R2-02/R2-03 và full release vẫn mở. No-follow/32 MiB bound là giới hạn đọc được ghi rõ; không claim full namespace/linearizable/multi-file snapshot guarantee.

Local: **79/80 Python + 4/4 Node**, source/RootHide static-package gates, 18 negative controls, 14 exact fragments, four compile/run recipe captures/diff/preservation pass; Keychain Windows failure như trước. New native tests và existing full-PXPaths suites chờ macOS CI. R2A implementation/fixtures/report và movement decision giữ nguyên. Chưa có actual performance hoặc device acceptance mới.


## 10. Đợt 2C — shared security reader (2026-12-01)

[Báo cáo R2C](PATCH-R2C-security-reader-error-authority.md), code baseline `cd5899e`, sửa shared-reader fallback nhập lỗi canonical với missing key: reuse existing source decoder; nil/error trả nil trước defaults, còn valid dictionary thiếu key hoặc absent file vẫn giữ legacy canonical-suite fallback. Explicit canonical false/present invalid scalar không bị stale legacy value thay thế. Key copy trước providers, raw/conversion TLS guards, optional fault containment và finally cleanup/errno restore được bổ sung; caller scalar defaults và captured-only RootHide authority giữ nguyên.

Không sửa byte nào ở writer/mirror/helper suffix hoặc hook/bootstrap/package/source engine. Đây không phải giải pháp serialize cfprefsd, atomic multiple keys, hay migrate independent security resolvers. Manifest thêm reader note/entry points, giữ statuses/counts/H5S-partial; R2-01 tiếp tục, R2-02/R2-03 và release vẫn mở.

Local: **80/81 Python + 4/4 Node**, source/RootHide static-package gates, 14 negative controls, three exact reader fragments, four compile/run recipe captures và preservation/diff pass; Keychain Windows failure giữ baseline. Native fixture mới link real decoder/snapshot, live branch chạy dưới cả defines và injected branch có explicit no-live-fallback cases; role/defaults backends là facades. Chưa compile/run native tại Windows; existing actual-store security matrix và fixture mới cần macOS CI. Không có benchmark/device sign-off mới.

## 11. Đợt 2D — UA security policy / initial independent-reader cohort (2026-12-01)

[Báo cáo R2D](PATCH-R2D-UA-security-reader-authority.md) sửa rootful UA resolver nhập decode/I/O error với absence. Chỉ ENOENT cho pathname alias; present source dùng existing bounded decoder. Failed source không đọc defaults; valid missing-key/absent-file compatibility, scalar defaults và cache TTL/epoch/revision giữ nguyên. Captured RootHide memoization/body và toàn bootstrap/package không đổi.

R2-03 bắt đầu disposition cohort shared/UA/Theme/AppVersion/LocaleTimeZone: hai family đã fix R2C/R2D; Theme/AppVersion không có cùng legacy fallback discrepancy tại boundary đã xét, giữ existing regressions. LocaleTimeZone typed scalar/array validation, repeated reads và captured authority còn OPEN để kiểm/sửa tiếp; không coi cohort này là full active-hook audit. Manifest giữ statuses/counts/H5S-partial; R2-01–03 cùng release vẫn mở.

Existing UA native matrix mở rộng với real source decoder/tempfiles + controlled presence/defaults/view/WebKit dependencies; bốn scheme × ARC compile/run pairs vẫn giữ trong CI. Local **80/81 Python + 4/4 Node**, 10 negative source controls, exact fragments/recipes/preservation/diff và source/RootHide static-package gates pass; Keychain Git Bash permission failure giữ baseline. Native compile/run, Theos/device và đo performance chờ môi trường macOS/iOS; không có pass mới được suy ra từ source tests.

## 12. Đợt 2E — LTZ typed projection / fallback / reentry (2026-12-01)

[Báo cáo R2E](PATCH-R2E-locale-timezone-boundaries.md) xử lý cohort LocaleTimeZone đã mở ở R2D: scalar type guards, whole-list language validation, một dictionary trong mỗi projection và CF NULL fallback. Preparation TLS guard/catch/finally tách khỏi native dispatch; C guard/lock được restore trên exceptional exits. Capture/mutation cũng giữ inherited C guard để getenv/tzset callback không đi vào own projection rồi lấy lại once/lock. Normal scope/value/mode fallback, `%orig` counts/ownership/buffers, TZ reassert/restoration, constructor/observers và JS policy được giữ.

Existing live-only LTZ authority ở cả rootful/RootHide **chưa chuyển sang captured runtime view**; đó vẫn là mục OPEN cùng raw-reader bounds, notification ordering, external TZ writers và WebKit controller/config lifetime. One read không phải source transaction hoặc atomic scope/security snapshot. R2-01–03 chưa complete; manifest chỉ thêm reader evidence, giữ statuses/counts/H5S-partial và release NOT_READY.

New native fixture extract 12 preparation helpers, 14 hook bodies và Web-active predicate; dùng real Foundation/CF/projection module với controlled source/scope/CF-factory/libc dependencies. Bốn scheme × ARC compile/run pairs được nối CI/release. Local **81/82 Python + 4/4 Node**, source/RootHide static-package gates, negative controls/CHECK/exact extraction/recipe/preservation/diff pass; Keychain Git Bash permission failure giữ baseline. Native/Logos/Theos và actual device/profile/performance còn chờ macOS/iOS, không suy ra pass từ recipe capture.

## 13. Đợt 2F — LTZ Web / canonical controller owner (2026-12-01)

[Báo cáo R2F](PATCH-R2F-locale-web-staging.md) sửa stale memo sau app clear/partial script mutation, và scope-off early return để lại config cũ cho future navigation. Actual script source/order được kiểm trước skip; previously installed controller có thể stage null, pristine unscoped không bị inject. JSON active failure không giả thành null/success; mutable desired name được detach, retry sau partial add không đòi xóa scripts của app.

LTZ installer và canonical Canvas owner có main-thread/per-controller reentry guards, named finally cleanup; canonical owner giữ child order và propagation của exception ngoài LTZ. Không queue/block background call; một later main getter/construction pass có thể stage đồng bộ. Base/config v1, constructors/observers/Logos hook bodies, typed/libc R2E và rootful/RootHide authority/bootstrap giữ nguyên.

**Script history vẫn OPEN:** actual changes còn append config, chưa bound memory/startup cost. Public remove-all và foreign-script ordering không cho phép coi naive pruning là behavior-preserving; Node có counterexample. Không ký immediate/global/live-document scope revocation, offscreen controllers, content-world isolation hoặc toàn Canvas completion. Manifest giữ 19/25, statuses/H5S-partial; R2-01–03/R3/R4 và release vẫn mở.

Local **82/83 Python + 5/5 Node**, source/RootHide static-package gates, 18 negative controls, six exact extracted bodies/CHECK/four compile-run recipe captures/preservation/diff pass. Keychain Git Bash permission failure giữ baseline. New native fixture dùng WK/scope/child facades với real Foundation/associations/GCD/JSON; Node VM không phải native WebKit. Mac compiler/Logos/Theos/device và performance sign-off vẫn pending.

## 14. Đợt 2G — Canvas settings / runtime update tuple (2026-12-01)

[Báo cáo R2G](PATCH-R2G-canvas-settings-runtime-packet.md), baseline `e5d374f`, sửa bool/level/master selector-crash paths và nonce unsupported selector. Caller defaults, clamp/normal NSString conversions, NSNumber uint32 conversion, primary-before-legacy priority, Full Test Mode override và FNV/PRNG giữ nguyên. Runtime builder dùng một settings map cho master/noise/nonce/stable, clear failure marker và chỉ publish output khi có đủ marker/script.

Rootful reader chỉ thử legacy pathname sau ENOENT, valid empty source authoritative; decoder errors không bị nhập với absence. Existing bounded regular-file decoder được reuse, skip duplicate primary path. RootHide giữ captured-only/no-live policy, thêm valid/type checks và guard/cleanup; không chuyển ctor/prime/bootstrap sang async. R2F owner/Web flow cùng hooks/observers và source engines giữ nguyên.

Cache TTL/wall-clock/reentry/invalidation/session-reset publication và notification traversal còn **OPEN P1 kế tiếp**, chưa được single-map packet hoặc typed scalar giải quyết. Rootful live authority/identity tuple/cfprefsd/cache ordering và native private data-format behavior vẫn partial; không ký full Canvas, full source enrollment hay release.

Local **83/84 Python + 5/5 Node**, source/RootHide static-package gates, 18 negative controls, exact 14 bodies/CHECK/four compile-run recipe captures/preservation/diff pass. Native fixture link actual decoder/schema/FNV với snapshot/provider/formatter dependencies được kiểm soát; Windows chưa compile/run native/Logos/Theos. Keychain Git Bash permission failure giữ baseline; R3 device/CI và R4 measurements vẫn pending. Manifest counts/statuses/H5S-partial không đổi.

## 15. Đợt 2H — Canvas cache/reset epochs và lock boundary (2026-12-02)

[Báo cáo R2H](PATCH-R2H-canvas-cache-reset-lifecycle.md), baseline `bd53646`, sửa old decision/session candidate publish sau notification clear/reset. Immutable map snapshots + separate decision/seed epochs đặt Foundation lookup/boxing/copy ngoài mutex, giữ displaced roots đến sau unlock. Decision warm/miss đều reject observed invalidation; same-key winner được adopt, unrelated keys merge. Seed giữ range/session policy, settings-only clear không rotate, observed reset retry một lần rồi neutral uncached fallback nếu reset storm.

Rootful TTL vẫn exclusive 300s nhưng dùng continuous monotonic raw clock, không bị wall-clock negative age. RootHide decision giữ captured providers và bỏ unused cache/clock work. Nil roots thay mutable initialization nên chỉ bỏ obsolete cache-init call trong ctor; bootstrap/prime/admission/observers/%init còn lại nguyên vẹn. Refresh cache epochs clear trước existing document staging; không thay traversal/queue/exception propagation của stage.

Native fixture mới extract 10 bodies, real Foundation/mutex/GCD và controlled clock/RNG/provider/factory/stage dependencies; bốn scheme × ARC compile/run pairs. Local **84/85 Python + 5/5 Node**, source/RootHide gates, 20 negative controls/CHECK/extraction/recipe/preservation/diff pass. Keychain Git Bash permission failure còn baseline. Windows chưa native compile/run; sleep/wake/actual source/Darwin/UIKit/Logos/Theos/device/performance còn pending.

P1 kế tiếp là UI notification traversal/lifetime/ordering/offscreen coverage; cache contention/copy cost và R2F script-history bounds còn cần R4/design evidence. Không nâng thành global source publication/undelivered-notification guarantee hoặc full Canvas completion. R2-01–03/R3/R4, manifest 19/25/statuses/H5S-partial và release NOT_READY giữ nguyên.

## 16. Đợt 2I — Canvas notification traversal / main-queue lifecycle (2026-12-02)

[Báo cáo R2I](PATCH-R2I-canvas-notification-traversal.md), baseline `eb411df`, cô lập optional staging exception theo node và discovery boundary; named finally cleanup dọn walker roots dưới cả ARC modes. Giữ normal main call inline và DFS order, main-only running/again guards chuyển synchronous reentry thành một later pass. Background bursts chia sẻ một pending job dưới scalar-only mutex; nested main run loop không requeue spin khi outer walk còn active. Job không capture UI/snapshot trước execution; snapshot lexical/inherited semantics, document-start installer, R2F–H helpers/refresh và bootstrap/package giữ nguyên.

Strong pointer-identity visited table chống duplicate/cycle trong fixed graph, đổi peak retention thành O(V); không có benchmark hoặc frame budget mới. Continuous notification storms, actual scene-helper behavior/lifetime, offscreen/global/live revocation, source ordering và script history còn OPEN/design/evidence. Không coi per-walker containment là mọi UIKit/helper code đã exception-safe.

Local **85/86 Python + 5/5 Node**, source/RootHide gates, 20 negative controls/CHECK/exact extraction/bốn compile-run recipe captures/preservation/diff pass; Keychain Git Bash permission failure giữ baseline. New fixture extract bốn production functions, real Foundation/identity table/mutex/GCD và controlled UI/installer/scope facades. Windows chưa native compile/run/Logos/Theos/device/performance; R3/R4 và release NOT_READY giữ nguyên. Manifest 19/25/statuses/H5S-partial không đổi.

P1 tiếp theo: disposition findings của active GPS đang hỗ trợ và thu actual CI/device evidence R2E–I. Movement vẫn DEFERRED_COMPATIBILITY, Backup/Restore giữ roadmap riêng; R2-01–03 chưa complete.

## 17. Đợt 2J — active GPS preparation / setter / delegate callback boundaries (2026-12-02)

[Báo cáo R2J](PATCH-R2J-active-location-callback-boundaries.md), baseline `bc418ce`, sửa `setDesiredAccuracy:` gọi original lần hai khi native/client throw: scalar preparation tách khỏi một native dispatch, giữ active best accuracy và off input/sentinels. Snapshot/policy và callback preparation có TLS admission trước providers; nested preparation decline projection, ordinary nested app delivery vẫn là new event. Named roots/parameters và cả hai block trampolines có finally cleanup, batch indexed trên original array và reject malformed shape trước preparation; delegate setter vẫn install-before-original/identity/once.

Manager, movement, snapshot model/jitter/RNG, sensors/geocoder/circular projection, constructor/bootstrap và package không đổi. Manager GPS file authority, live pin/toggle invalidation/restart contract, negative-cache behavior, zero sentinel/wall clock, I/O dưới monitor và cross-thread state tuple được inventory là OPEN; central hook scope không dùng legacy common-app fallback API. Movement vẫn DEFERRED_COMPATIBILITY, không áp dụng defer cho active GPS.

Local **86/87 Python + 5/5 Node**, source/RootHide gates, 24 negative controls/CHECK/exact fragments/tám compile-run recipe captures/preservation/diff pass. Keychain Windows Git Bash permission failure giữ baseline. New fixtures dùng exact helper/hook bodies với provider/scope facades và separate real-runtime production adapter; Windows chưa native/Logos/Theos/device/performance pass. Existing ABI/inheritance/super/geocoder matrices không bỏ. Manifest 19/25/statuses/H5S-partial giữ nguyên; R2-01–03/R3/R4 và release NOT_READY còn mở.

P1 tiếp theo là GPS manager pin/toggle/read-state cohort theo inventory; CI/device evidence R2E–J vẫn cần gắn candidate. Không mở movement simulator hoặc Backup/Restore roadmap.

## 18. Đợt 2K — GPS preferences / positive cache / read-state admission (2026-12-02)

[Báo cáo R2K](PATCH-R2K-gps-manager-read-state.md), baseline HEAD `bc418ce` cộng pending R2J được bảo toàn. Init toggle/pin lấy một immutable settings map; typed pin/toggle readers reuse existing decoder và TLS/finally cleanup. Valid zero có known flag, không còn implicit zero-only polling; positive TTL giữ exclusive 15s với continuous raw clock, valid zero time và rollback/failure checks. Cache root/epoch reject observed stale publication; state epoch reject adoption sau newer pin/toggle. Hot getters/enablement đọc ngoài own monitor, modifier giữ snapshot/accuracy rồi gọi native metadata/construction ngoài monitor. Cold toggle command còn monitor cũ, thêm newer-intent reentry checkpoint.

GPS vẫn live preference riêng, ngoài runtime snapshot schema; không thêm negative TTL, observer/polling/worker hoặc global writer transaction. Missing/concurrent miss I/O, cross-process live-update/restart/invalidation, writer acknowledgement/order và sensor tuple vẫn OPEN. Model/jitter/RNG/movement, R2J/Tweak/bootstrap/package/source engines giữ nguyên; movement vẫn DEFERRED_COMPATIBILITY.

Local **87/88 Python + 5/5 Node**, source/RootHide gates, 22 negative controls/CHECK/25 exact bodies/four compile-run recipe captures/raw-byte preservation/diff pass. Keychain Git Bash baseline còn lỗi. Fixture dùng real decoder/Foundation/CoreLocation/associations nhưng selected class slice/path/scope/checkpoints là controlled boundaries; Windows chưa native/Logos/Theos/device/R4 pass. Combined R2J+R2K cần CI evidence, không có build confirmation mới tự suy ra. Manifest 19/25/statuses/H5S-partial, R2-01–03/R3/R4 và release NOT_READY giữ nguyên.

P1 tiếp theo là GPS writer acknowledgement/ordering và live pin/toggle contract, cùng manager/sensor state tuple. Backup/Restore roadmap giữ riêng.

## 19. Đợt 2L — GPS acknowledged writers / receipt adoption / partial feedback (2026-12-02)

[Báo cáo R2L](PATCH-R2L-gps-acknowledged-writers.md), baseline `fda8975`, thêm frozen patch + process-local serialization + atomic write/read-back receipt cho hai GPS keys. Manager legacy void selectors gọi verified overloads; RAM/cache/notification chỉ adopt sau acknowledged write và current-receipt checkpoint. Atomic attempt version được advance trước I/O, nên unverified later write cũng revoke old adoption receipt; false/error không phải disk rollback proof. Currentness không lấy writer gate trong state monitor, writer không callback manager/observers.

TargetRegion giữ primary success/security notifications khi secondary GPS fail nhưng có `gpsCommitted=NO` và warning feedback thay fully pinned; configured path thống nhất manager. Source-only APIs chưa auto propagate pin/toggle tới mọi live manager/cache; live-update/invalidation, cross-process writers/durability và sensor tuple vẫn OPEN. No new schema enrollment, bootstrap/package/hook/movement change; reader/model/jitter và legacy path methods bảo toàn.

Local **88/89 Python + 5/5 Node**, source/RootHide gates, 21 negative controls/CHECK/exact fragments/10 compile +14 run recipe captures/preservation/diff pass. Keychain Windows failure giữ baseline. Actual writer/manager/TargetRegion native fixtures được nối/mở rộng; Windows chưa native/Logos/Theos/device/performance pass cho candidate. Manifest 19/25/statuses/H5S-partial, R2-01–03/R3/R4 và release NOT_READY giữ nguyên.

P1 tiếp theo: live pin/toggle versus restart/invalidation và manager/sensor tuple, với explicit remaining file-only/cross-instance scope; không mở movement hoặc Backup/Restore roadmap.

## 20. Đợt 2M — coherent raw sensor tuple / failure admission (2026-12-03)

[Báo cáo R2M](PATCH-R2M-sensor-state-tuple.md), baseline HEAD `fda8975` cộng pending R2L được bảo toàn. Active sensor lấy raw speed/course/mode và generation từ một immutable snapshot qua manager value API; không trộn ba live nonatomic getters với generation khác. Nil model hoặc preparation exception trả toàn zero tuple. TLS admission trước runtime operation/providers và finally dọn named roots, giữ normal callback/transform algorithms và raw scalar semantics.

Variation getter/setter dùng snapshot monitor; legacy realistic helper chỉ thêm short monitor cho reported pair. Shared static trajectory history/config reads và public legacy scalar getters chưa được coi thread-safe; helper chưa có in-repo activation caller được tìm thấy. GPS builder/jitter/RNG/path movement, R2L writer/TargetRegion, synchronous RootHide bootstrap/ElleKit/package giữ nguyên. Live pin/toggle file-only/cross-instance invalidation/restart contract vẫn OPEN; tuple không tạo global source/scope atomicity hay revoke callback đã admit.

Local **89/90 Python +5/5 Node**, source/RootHide gates, 19 negative controls/CHECK/exact fragments/8 compile +8 run recipe captures/preservation/diff pass; Keychain Windows baseline failure giữ nguyên. Native fixtures nối cả hai schemes/ARC modes, chưa execute tại Windows; R3/R4 và release NOT_READY giữ nguyên. Manifest counts/statuses/H5S-partial không đổi. P1 tiếp theo: live pin/toggle propagation/restart contract, rồi actual candidate evidence; không mở movement hoặc Backup/Restore roadmap.

## 21. Đợt 2N — GPS explicit reload / reopen contract (2026-12-09)

[Báo cáo R2N](PATCH-R2N-gps-explicit-reload-contract.md), baseline `b80c1ee`. Source-only saves không tự propagate đến existing managers/processes; TargetRegion successful feedback nay yêu cầu đóng/mở lại app đích và trả `gpsRequiresAppReopen`. Không thêm automatic IPC/observer/timer hoặc live-update guarantee. New cold `reloadSpoofingStateWithError:` nạp pin/toggle/cache/RAM từ một typed map; failure không adopt, supersession được kiểm bằng manager/cache epochs và same-process writer read-overlap epoch. Source-only write cũng invalidate in-flight reload; busy writer bị reject trước I/O, không chờ writer gate dưới state monitor. Existing init/hot hooks giữ nguyên.

Sửa riêng toggle-on sau pin removal: invalid/missing pin clear stale known coordinate và current model. Snapshot identity/generation/RNG giữ khi reload effective state không đổi; old per-object snapshots vẫn mang logical update cũ. External/raw/cross-process writes, callback đã admit, legacy static trajectory/config reads và full manager thread safety không được boundary này đóng. Movement/Backup roadmap, bootstrap/ElleKit/package và manifest 19/25/statuses/H5S-partial giữ nguyên.

Local **89/90 Python +5/5 Node**, source/RootHide gates/24 negatives/CHECK/exact fragments/10 compile +14 run recipe captures/preservation/diff pass; Keychain Windows baseline failure giữ nguyên. Native fixtures đã mở rộng trong existing CI lanes nhưng chưa execute tại Windows. R3 candidate evidence, R4 profiling và remaining R2 authority/findings còn mở; release NOT_READY. Immediate cross-process GPS propagation là unsupported behavior hiện tại, không được coi là đã implement bằng lời khuyên reopen hoặc explicit local API.

## 22. Đợt 2O — Identifier settings presence / load authority (2026-12-09)

[Báo cáo R2O](PATCH-R2O-identifier-settings-authority.md), baseline `b0ec2ee`. `loadSettings` chỉ chọn legacy sau canonical ENOENT; không dùng existence false như missing proof. Live manager/rootful branches reuse real bounded decoder và complete packet validation. Corrupt/unreadable sources reject trước RAM/cache adoption, không raw fallback/default repair. Observed selected-file disappearance/replacement và canonical appearance trong legacy read reject packet. Private reader có path detach, TLS/finally/errno handling; manager recovery/capture và RootHide injected early-return giữ nguyên.

Normal source/default/normalization/cache-change policy và writer/hook/bootstrap/GPS/package/movement giữ nguyên. Rootful error behavior nay preserve old RAM như manager; không claim immediate revocation, global source tuple atomicity, full loadSettings lifetime/thread safety hoặc toàn tlinkSettings enrollment. Existing device-group fixture giữ manager/cache/failure cases và thêm rootful corrupt-source case; new helper fixture nối bốn scheme×ARC lanes.

Local **90/91 Python +5/5 Node**, source/RootHide gates/24 negatives/CHECK/exact fragments/6 compile +10 run recipe captures/preservation/diff pass. Keychain Windows baseline failure giữ nguyên. Native/Theos/device/R4 evidence chưa có mới tại Windows; manifest 19/25/statuses/H5S-partial và release NOT_READY không đổi. Remaining R2 authority/defaults/publication boundaries vẫn mở.

## 23. Đợt 2P — scope cache time validity / rollback discovery (2026-12-10)

[Báo cáo R2P](PATCH-R2P-scope-cache-clock-validity.md), baseline `8f4ff0e`. Hai live scope decision caches reject negative/nonfinite ages, giữ exclusive 30s TTL. Missing-app reload phục hồi khi prior marker future/nonfinite, giữ ordinary strict >60s và không đọc source khi current clock nonfinite. Hai scalar helpers không thêm object/I/O/lock; RootHide captured bypass, packet shapes và existing source/adoption/error/log policies giữ nguyên.

Local **91/92 Python +5/5 Node**, source/RootHide gates/16 negatives/CHECK/exact fragments/6 compile +10 run recipe captures/preservation/diff pass. Keychain Windows baseline failure giữ nguyên; native/Theos/device/R4 evidence chưa có mới. Future packet và actual source-discovery cases được thêm vào existing device fixture; new controlled-clock fixture nối bốn scheme×ARC lanes. Không claim monotonic real-time TTL, mọi source revocation/convergence hoặc toàn manager concurrency. Manifest 19/25/statuses/H5S-partial, R2-01–03 và release NOT_READY giữ nguyên.
