# R2D — UA policy: canonical errors và legacy fallback

Ngày 2026-12-01, HEAD `cd5899e` cùng working tree R2C được giữ nguyên. R2-01 tiếp tục; R2-03 bắt đầu disposition cho một cohort security readers, chưa phải kiểm kê/đóng toàn bộ active hooks. [Closure status](AUDIT-CLOSURE-STATUS-2026-12-01.md) vẫn PARTIAL / release NOT_READY.

## Finding / patch

**R2D-01 — High, bug precedence ở mức source; chưa có device reproduction.** `TLinkIOSTweak/IOSVersionHooks.x`, `PXReadSecuritySettingsDict` và rootful `PXUACurrentPolicy`: nil từ raw plist decoder có thể là absence, corrupt bytes, wrong root hoặc I/O failure. Resolver cũ thử pathname alias khi decode thất bại, sau đó luôn tạo canonical defaults suite. Nếu suite còn `uaSyncHeaderAndJS=YES`, failed source vẫn có thể bật sync; debug/mobile-build keys có cùng fallback. Không phải mọi policy field đều default OFF.

Reproducer được enroll: canonical corrupt/empty/wrong-root, alias/default backend còn YES, invalidate policy rồi gọi loader. Source cũ có thể trả enabled từ alias/defaults; corrected loader không hỏi các nguồn đó sau canonical failure. Native execution còn chờ CI.

Patch giữ hai pathname cũ. Helper `PXUAReadSecurityDictionaryAtPath` phân loại `lstat`: chỉ ENOENT là absence; lỗi khác trả nil. Present input dùng existing `PXReadRuntimeSourceDictionary`, immutable dictionary và bounded regular-file validation. Primary absent mới thử `/private/var` alias. Nil/error từ resolver không tạo/đọc defaults; policy được build bằng established scalar defaults. Valid dictionary thiếu key, gồm `{}`, hoặc cả hai paths absent vẫn dùng canonical-suite compatibility fallback. Present false/malformed field vẫn không bị legacy value thay thế.

Policy packet 1 giây, exclusive TTL, epoch/revision arbitration, reentry guard, typed conversions/default values và notifications giữ nguyên. Error packet cũng có TTL hiện tại; không thêm busy retry. RootHide captured view, per-view memo, no-live-fallback branch và synchronous bootstrap không đổi. Optional provider exceptions vẫn theo propagation/finally contract cũ; không lén biến chúng thành successful policy reads.

## Authority / compatibility giới hạn

- Đây là sửa error-vs-missing precedence của một rootful reader, không chuyển rootful sang runtime snapshots, không đổi key/path/schema/suite hoặc writer/mirror ordering.
- Preflight + existing decoder không pin descriptor hay namespace; file mất sau preflight có thể được decoder coi là absent. Không có linearizable read, final alias/canonical CAS hoặc multi-file snapshot guarantee. `/var` và `/private/var` thường là aliases trên device; fixture tách chúng để kiểm branch order, không chứng minh chúng là hai authority độc lập trên iOS.
- Existing decoder preflight bound là **64 MiB**, không phải strict 32 MiB, và vẫn có TOCTOU giữa metadata/read. Không thêm source lease/recovery hoặc synchronous source-owner lock vào getter.
- `cfprefsd`, live missing-key defaults fallback và unenrolled raw writers vẫn partial. Missing-key fallback được giữ có chủ đích; patch không tuyên bố xóa mọi khả năng stale mirror state hoặc immediate revocation.
- RootHide/ElleKit package, injection, cold bootstrap và active hooks khác không đổi. Không sửa deferred movement hoặc Backup/Restore roadmap.

## Reader cohort disposition ban đầu

| Resolver / function | Evidence và disposition trong lượt này |
|---|---|
| Shared `PXReadSecuritySetting` | R2C đã sửa decode-error/defaults conflation, có dedicated matrix. Giữ source/fixtures nguyên vẹn; không coi đó là full security authority. |
| IOSVersion `PXReadSecuritySettingsDict` / `PXUACurrentPolicy` | **FIX R2D-01 + expanded existing native matrix**; RootHide policy body giữ nguyên. |
| Theme `PXThemeRootfulEnabled` | Existing `PXThemePresenceAtPath` phân biệt missing/unreadable; present invalid dictionary return NO trước defaults. Không thấy cùng error/defaults bug tại boundary này; covered bởi existing `test_theme_boundaries.py`. Đây không phải sign-off toàn Theme/IO/authority. |
| AppVersion `PXAppVersionSpoofMasterEnabled` | Existing disk-only master dùng typed scalar + catch/TLS/finally; không có legacy defaults fallback tại đây. Không cần patch cùng discrepancy; existing `test_app_version_boundaries.py` vẫn là gate. Không suy ra full AppVersion consistency. |
| LocaleTimeZone `LTZSecuritySettings`, `LTZTargetRegionEnabled`, `LTZTimeSpoofingMode`, `LTZEffectiveTimeZoneName` | **OPEN next cohort.** Raw live-file resolver riêng; boolValue/integerValue chưa type-guard và preferred-language elements chưa validate. Malformed collection scalar có source-level selector-crash path. Nhiều helper có thể read lại trong cùng hook và RootHide chưa dùng captured map. Cần explicit scope/value/authority tests trước sửa; không waive bằng compatibility limitation hay tự migrate authority trong R2D. |

Đây chỉ là initial cohort; R2-03 còn active GPS và các hook families khác. Chưa có kết luận đã đọc/audit toàn source của toàn repository trong lượt này.

## Regression / evidence

Mở rộng existing `scripts/test_ua_policy_and_sync.py --native` / `tests/PXUAPolicySyncTests.m`, vẫn bốn pairs rootful/RootHide × plain ARC/ARC exception cleanup tại `-O0`. CI/release gates đã enroll suite này; không nhân thêm native jobs. Link real SourceStore/Publisher cho real decoder; dependency calls preflight/decoder/defaults được facade có kiểm soát. RootHide view và WebKit objects vẫn là facades, không phải actual device/WebKit acceptance.

New cases: fake decode/EACCES/ENOTDIR và alias error, no-default/no-alias counters, warm error packet không polling, invalidation recovery; real disposable files cho absent/valid empty/canonical false/present malformed fields/corrupt/empty/wrong root/directory/symlink/oversized sparse input, invalid alias và repaired canonical. Permission denial dùng injected EACCES, không giả đã test actual iOS sandbox. File paths được map vào private temp directory; defaults backend không dùng real user preferences. Existing policy/sync/lifetime/concurrent-packet assertions được giữ.

Local Windows: **80/81 Python + 4/4 Node**, source hardening/RootHide static-package gates; source mutation controls, exact dependency-substituted fragments, CHECK arity, four compile/run recipe captures, preservation và diff checks. Chỉ suite Keychain migration có baseline Git Bash `/c/Users/ADMIN` permission failure. Không compile/run native/Foundation/Logos/Theos ở đây; enlarged matrix và actual iOS build chờ macOS CI. Không có device/performance pass mới.

## Relative cost / disposition

Warm path giữ cùng scalar lock/cache read, **negligible additional work** vì helper chỉ chạy sau miss. Cold path thêm metadata probe trước bounded decoder và giữ tối đa hai pathname preflights: **low–moderate relative cost**, synchronous I/O vẫn tồn tại, chưa benchmark. Corrupt-source case bỏ alias/defaults work; không suy ra whole-app speedup. Không thêm allocation/dispatch/IPC trên mỗi warm hook call, lock scope hoặc logging mới.

Đóng R2D-01 ở mức implementation + enrolled regression; native validation pending. Manifest chỉ thêm reader evidence, giữ `4C.2H5S-partial`, **19 sources / 25 writer records** và mọi enrollment statuses. R2-01–03 cùng R3/R4 vẫn mở.
