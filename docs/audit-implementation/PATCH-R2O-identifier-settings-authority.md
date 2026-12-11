# R2O — IdentifierManager settings presence / error authority

Ngày 2026-12-09; baseline `b0ec2ee`, working tree sạch, đã có R2N. [Closure status](AUDIT-CLOSURE-STATUS-2026-12-01.md) vẫn PARTIAL / release NOT_READY; không suy native/device pass từ commit hoặc source gates.

## Findings / implementation

| ID / severity / certainty | File + function; lỗi / impact / reproduce | Fix |
|---|---|---|
| R2O-01 / Medium / confirmed source error-policy bug | `common/IdentifierManager.m`, `loadSettings`: dùng `fileExistsAtPath:` để chọn legacy khi canonical có thể không truy cập được. Legacy có flags cũ có thể được nạp thay vì báo lỗi canonical. Foundation xác nhận NO còn bao gồm trường hợp không xác định được existence, kể cả parent không truy cập được; không đồng nghĩa ENOENT. | Private `PXCaptureIdentifierSettingsSources`: canonical authoritative khi present; chỉ cho legacy sau observed ENOENT. Lỗi probe khác trả NSError trước source reads. Manager giữ recovery + source capture; rootful injected vẫn live reader. |
| R2O-02 / Medium / confirmed failure-path inconsistency | Cùng method, rootful non-manager branch dùng raw `dictionaryWithContentsOfFile:`. Canonical corrupt/unreadable trả nil có thể được coi như settings chưa initialized rồi adopt defaults, trong khi manager branch đã dùng error-aware decoder. Scope mới còn có thể được adopt cùng defaults đó. | Hai live branches dùng cùng bounded decoder + existing packet validator. Read/type failure trả trước settings/scope assignment và cache invalidation, giữ old memory/error convention. RootHide injected early-return không đổi. |
| R2O-03 / Medium / potential external namespace race | Canonical xuất hiện sau khi legacy được chọn, hoặc selected file bị xóa/replace trong lúc đọc: old loader không có checkpoint, có thể adopt old settings dù canonical mới đã hiện diện. Source gate chỉ bao cooperating writers. | Capture selected leaf metadata, recheck observed device/inode/size/presence sau hai reads; legacy path chỉ được accept nếu canonical vẫn ENOENT. Phát hiện drift trả failure, không tự retry hoặc chọn bản cũ. Không claim descriptor-held atomic namespace hoặc detect mọi in-place write. |
| R2O-04 / Low / defensive preparation boundary | Reader mới có path copies và decoded roots qua runtime/filesystem providers; reentry/exception có thể phá lifetime nếu chỉ dựa vào implicit strong cleanup trong plain ARC. Đây không phải chứng minh old loader có leak trên device. | TLS admission trước path providers, ba owned path copies trước reads, named finally cleanup + errno restoration. New boundary không log/write/create directory hoặc wait/dispatch. |

Không có Critical/High mới được khẳng định. R2O-01 được đối chiếu [Apple `fileExistsAtPath:`](https://developer.apple.com/documentation/foundation/filemanager/fileexists%28atpath%3A%29?language=objc); source inference về legacy revival dựa trên actual fallback branch. Native fixture inject EACCES để reproducible ở mọi host; không báo đã tái hiện sandbox denial trên iOS.

## Flow và behavior

Manager: existing standalone recovery → source capture → presence selection + settings/scope reads + existing validation → prepare memory → adopt settings/scope → existing scope-change cache invalidation. Rootful injected bỏ recovery/capture như trước, dùng live reader trực tiếp. RootHide injected vẫn return trước path/read/source effects; captured getter/bootstrap paths khác không đổi.

Reader trả một immutable packet từ decoder maps. Valid canonical false/empty/missing-key semantics giữ nguyên; canonical empty không phải lý do chọn legacy. Canonical genuinely absent giữ fallback legacy. Missing cả hai settings sources và scope là empty dictionaries, loader dùng defaults mà không materialize file. Existing typed-validator error 6039 giữ nguyên; probe errors giữ POSIX code, reentry/namespace/preparation failure dùng 6060. Successful load giữ prior shared-error convention; không tự clear một error cũ chỉ để báo xanh.

Intentional failure behavior change ở rootful non-manager: malformed/unreadable source bị reject, không tự adopt defaults hoặc partial scope. Điều này **giữ last accepted RAM**, không bảo đảm immediate revocation khi source lỗi. Callers cần xem `lastError`; không được hiểu failure là đã disable. Manager đã có memory-preservation convention cho validation/capture failure.

No raw fallback sau decoder failure. Các nhánh captured fallbacks cũ bên trong `loadSettings` được bỏ vì RootHide non-manager đã early-return và live packet failure nay return rõ ràng. Không chuyển rootful sang captured authority hoặc thay source precedence của các getters khác.

Rootful non-manager nay cũng nhận shared-decoder rejection của oversized/nonregular/symlink **leaf**, thay vì dựa vào raw Foundation read. Parent aliases của configured paths không đổi. Đây là compatibility tightening có chủ đích; không tuyên bố mọi custom leaf-symlink setup vẫn hoạt động. Actual jailbreak file layout/permissions cần R3, không suy từ host fixture.

## Race / memory / limits

- Paths được type/absolute/standardized validation và copy trước probes/reads. Không resolve current profile, migrate source hoặc repair permission. Helper private dùng configured settings paths, không phải arbitrary-file security capability.
- Manager source gate vẫn serialize cooperating sources; rootful injected không có global transaction mới. Settings và scope là hai reads; helper không claim atomic tuple đối với raw/external writers. Không đổi source engine, journal, source schemas hoặc defaults/cfprefsd authority.
- Selected disappearance/replacement và observed canonical appearance bị reject trước packet return. Same-inode/same-size in-place edits, changes sau final checkpoint và scope file changes sau read chưa được chứng minh loại trừ. Decoder vẫn có TOCTOU/namespace limits vốn có; pre-read size check không thành hard allocation bound trước concurrent file growth.
- No FD do helper sở hữu; reuse shared decoder. Named parameter/path/map roots được clear trong finally, sau đó guard reset và restore errno. Có selected weak tests trong hai ARC modes; không nhận đó là full exception-lifetime proof cho toàn `loadSettings`, Foundation, existing fixture wrappers hoặc caller captures.
- Existing whole-method reentry, concurrent settings/scope RAM adoption, default mirrors và independent reader authority còn ngoài boundary này. Không dùng một reader fix để nâng toàn `tlinkSettings` field thành enrolled.

## Performance

Đây là cold load correctness fix. Manager vẫn đọc hai maps; thêm selected-leaf metadata checkpoint và owned path copies. Rootful injected nay dùng shared decoder với explicit error/type checks. Relative extra cost dự kiến **low/moderate**, tùy source size/storage và call frequency; chưa có benchmark. Không thêm work vào hot hooks, timers, IPC, queues hoặc network. Obsolete raw-fallback/path diagnostics được bỏ cùng code path cũ, không claim logging/CPU improvement.

## Verification

New `scripts/test_identifier_settings_authority.py` / `tests/PXIdentifierSettingsAuthorityTests.m` extract đúng error helper, existing validator và reader. Real Foundation/temp filesystem/SourceStore decoder/Publisher dependency; namespaced lstat/read wrappers gọi real APIs trước selected fault/action. Four rootful/RootHide × plain-ARC/ARC-EH compile/run pairs được nối CI/release.

Cases: canonical explicit false/empty; valid legacy ENOENT; injected permission error trước reads; malformed settings/scope/scalar; missing sources không write; symlink/FIFO fail qua actual decoder; invalid path; canonical xuất hiện giữa legacy delivery; selected deletion/atomic replacement; path mutation; reentry; errno và selected weak roots sau exception/pool drain. RootHide define không tự chứng minh sandbox/device parity.

Existing device-group fixture compile exact loader với new reader/error helper và namespace read dependency về existing real-decoder wrapper. Rootful non-manager oracle nay count hai bounded reads, vẫn không recovery/capture. Thêm malformed-canonical case giữ exact RAM/cache và restore test bytes. RootHide injected no-op/counters giữ assertions cũ. Existing manager missing/validation/capture/failure/cache/load-save cases không bị bỏ.

Source transaction gate thay required `fileExistsAtPath`/raw-read spelling bằng actual helper + ENOENT/typed packet/failure-before-adoption invariants. RootHide static gate cũng thay raw-load spelling, giữ mọi save/sanitized-flags/secondary-field checks; không disable assertion để xanh.

Local Windows:

- **90/91 Python +5/5 Node pass**; only known Keychain Git Bash `/c/Users/ADMIN: Permission denied`, 4 failures /1 error /1 skipped.
- Source hardening, RootHide build/package static gates và metadata negatives 6/6 pass. **24 new negative controls**, CHECK arity, exact extraction và diff check pass.
- **6 compile +10 run calls captured**: new four scheme×ARC pairs, existing device-group two compiles×three runs. Capture không phải compile/execute; chưa có native assertion totals, Logos/Theos/device hoặc profiling pass mới.

## Preservation / disposition

Executable change chỉ trong `common/IdentifierManager.m`: hai POSIX includes, hai private helpers và prefix source-loading của `loadSettings`. Recovery/RootHide early return và phần defaults/normalization/scope preparation/adoption/cache tail giữ nguyên. Các identifier writer/generation/migration/publisher methods, GPS R2L–N, hook bodies, bootstrap/ElleKit/package, movement và Backup/Restore không đổi. Source manifest chỉ thêm reader note, giữ 19 groups /25 writers, statuses và H5S-partial.

Scoped raw-byte reconstruction kiểm full manager file; **479 baseline code/test/workflow files khác unchanged**. Hai new source/native fixture files được thêm riêng, không tính thành code coverage hay completion percentage.

R2-01 reader authority và R2-02/03 failure handling có source implementation cho boundary nêu trên; native acceptance cần CI. Remaining readers/writers/defaults/cache ordering của các partial fields vẫn mở. Bước tiếp theo là đối soát những boundary còn lại và gắn candidate-specific native/package/device evidence, không ký full Patch 4 hoặc release từ số lượng patch/tests.
