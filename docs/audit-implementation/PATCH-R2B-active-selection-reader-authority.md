# R2B — Canonical selection presence và live path reader

Ngày 2026-12-01. Baseline: code `c8d08d0` cộng R2A và tài liệu R1 đang trong working tree; không coi HEAD là toàn bộ baseline. Giữ nguyên R2A implementation/fixtures/report và quyết định movement. [Bảng closure](AUDIT-CLOSURE-STATUS-2026-12-01.md) vẫn ghi Đợt 2 IN_PROGRESS, release NOT_READY.

## Finding và quyết định authority

**R2B-01 / High, source-level wrong-profile fallback:** `common/PXPaths.m`, `PXActiveProfileID` trước đây chuyển sang legacy bất cứ khi nào canonical không cho valid `ProfileId`. Ví dụ canonical `{ProfileId: Unknown}` tồn tại và legacy `{ProfileId: old}`: resolver trả `old`. Không có path absence nào trong tình huống này. Khác biệt với ProfileManager guarded reader (chỉ fallback khi canonical absent) đã được ghi trong inventory R2A.

Resolver được dùng bởi rootful/manager profile paths, live identity build và producer snapshot capture. Vì vậy fallback có thể khiến các consumer đó lấy dữ liệu profile legacy cũ khi canonical hỏng/không đọc được. Đây là flow theo source, không phải khẳng định đã thu crash/device trace hoặc mọi writer đều commit vào wrong target: các owned writer còn có lifecycle/selection checks riêng.

**Quyết định:** canonical presence có thẩm quyền. Chỉ `ENOENT` khi mở canonical cho phép đọc legacy. Present nhưng rỗng, decode fail, invalid ID, lỗi permission/I/O, directory, FIFO, symlink hoặc oversized source trả nil; không tự chọn lại legacy/default/first profile. Canonical hợp lệ vẫn ưu tiên; canonical absent vẫn giữ legacy `ProfileId` rồi `currentProfileId`. Canonical vẫn yêu cầu field `ProfileId`; không thêm alias/schema migration mới.

Đây là thay đổi failure behavior có chủ đích để tránh phục hồi selection cũ. Không coi một canonical hỏng là missing rồi tự repair/write hoặc tạo thư mục. Việc operator/manager sửa nguồn hỏng là flow riêng. Nil selection không đồng nghĩa universal toggle OFF cho mọi hook hoặc proof toàn bộ source transaction đã fail closed.

## Implementation

`PXReadProfileSelectionRecord` là static helper trong module PXPaths hiện có:

- Mở một descriptor `O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK`. Chỉ open failure `ENOENT` đặt absence; các lỗi khác giữ absence false. Không chờ FIFO writer, không follow final leaf symlink.
- `fstat` yêu cầu regular file, size không âm và tối đa 32 MiB, phù hợp bound mỗi source dictionary hiện có. Đây là giới hạn mới tường minh cho live selection reader; legacy record lớn hơn bound trước đây có thể được Foundation đọc, nay bị từ chối.
- Đọc đủ length đã capture, tiếp tục khi short read/EINTR, từ chối premature EOF/error. Recheck descriptor/path inode-device-size trước decode để loại observed replacement/size drift.
- Binary/XML property-list decode thành immutable dictionary, reject wrong root; optional exceptions trả nil. Named data/record/path roots và descriptor close trong finally.

`PXActiveProfileID` có whole-operation thread-local reentry guard, named roots và finally restore guard/errno. Sau legacy read, kiểm canonical vẫn absent; nếu canonical xuất hiện hoặc probe lỗi thì bỏ candidate legacy. Không thêm retry loop, cache, source lease/lock, queue, timer, notification hay logging.

**R2B-02 / Medium, defensive ID boundary:** `PXValidatedProfileID` copy kết quả trim thành immutable string và reject U+0000 trước path-component operations. Giữ các quy tắc trim/128 UTF-16 units/Unknown/dot/slash/backslash cũ. NSString có thể chứa NUL, trong khi C pathname consumers dùng chuỗi kết thúc NUL; không phụ thuộc Foundation sẽ reject, throw hay encode từng trường hợp. Chưa có reproducer chứng minh actual Foundation trên thiết bị đã alias/truncate một ID như vậy; không ghi thành memory exploit đã tái hiện. Root/identity/deviceIDs path helpers tiếp tục delegate cùng validator nên unsafe ID trả nil trước filesystem boundary.

## Flow được bảo toàn và các giới hạn

Không đổi source paths, valid canonical priority, normal ID spelling/case/trim, legacy alias order, selected values hoặc public signatures. Các active path helpers giữ nguyên implementation và chỉ nhận nil khi selection không khả dụng. Không kiểm directory existence hay tạo identity directory tại reader.

RootHide injected captured branch, runtime read-scope/parser/publication schema, cold priming/AIDA64 fix, ElleKit/package/ARCHS và actual hook/ctor bodies giữ nguyên. Shared live resolver áp dụng cho rootful, manager và publisher sử dụng nó; không ép injected RootHide đọc live file hoặc chờ queue mới. Device acceptance vẫn cần xác nhận regular leaf/path behavior trên cả hai scheme.

Observed identity/size checks không phải global linearizability: canonical có thể đổi sau cuối probe; same-inode/same-size in-place mutation có thể không bị metadata check phát hiện; parent namespace không được pin bằng lifecycle capability. Những raw/external writers và multi-file tuples vẫn ngoài guarantee này. Snapshot producer đang capture dưới source gate cho cooperating writers; helper không làm mọi reader tự tham gia source transaction. Không thay những independent raw selection parsers chưa đối chiếu sang “đã migrated”.

32 MiB bound, no-follow và no-fallback-on-invalid là failure policies mới được ghi rõ; không nhận support symlink selection hoặc unbounded legacy payload. Parent aliases như `/var` → `/private/var` không bị cấm bởi final-leaf no-follow. Không tuyên bố privilege separation/hardlink defense hay toàn filesystem namespace race đã được giải quyết.

## Tests và evidence

New `scripts/test_active_profile_reader.py` extract **14 exact production functions**: selection reader/validator và path builders, với mobile-library root được thay bằng disposable fixture root. C IO wrappers inject selected failures/reentry và gọi real POSIX IO trên filesystem tạm ở các case thường. Default library-root discovery/dispatch_once không được exercise bởi fixture này; existing native suites vẫn compile/link full PXPaths module.

`tests/PXActiveProfileReaderTests.m` có differential case của precedence cũ: canonical Unknown + legacy old; old reference trả old còn corrected reader trả nil. Fixture enroll các case:

- Valid/absent/empty/corrupt canonical, missing/invalid ID, numeric/wrong-root records, legacy alias/absence/error; không đọc legacy khi canonical present invalid.
- Real directory/symlink/FIFO/sparse oversized leaves; size rejection trước payload read; source bytes không bị rewrite.
- Access/read/stat/optional exception faults, premature EOF, short reads/EINTR, same-thread reentry, TLS recovery và caller errno preservation.
- Atomic replacement trong descriptor read; canonical xuất hiện khi đang đọc legacy; next operation nhận repaired/new canonical.
- Legal legacy ID grammar, invalid components, NUL, detached mutable input; root/identity/deviceIDs helpers propagate nil và giữ valid path spelling; direct reader descriptor opens/closes cân bằng.

CI enroll bốn compile/run pairs rootful/RootHide × plain ARC/ARC exception cleanup, `-O0`, Foundation/POSIX. Không chạm production preferences/Darwin notifications/device apps. CHECK arity, exact extraction, **18 negative source controls** và bốn compile/run recipe captures pass ở Windows. Recipe capture **không phải compiler/native execution**.

Local regression: **79/80 Python + 4/4 Node**; source hardening, RootHide static/package gates pass. Remaining suite vẫn Keychain retirement Git Bash permission failure như baseline. R2A bytes, other PXPaths helpers, hook/bootstrap/source engine/package/movement được kiểm bảo toàn; `git diff --check` sạch. New native cases và existing SourceStore/publisher/profile suites có full PXPaths cần macOS CI; chưa có build/device/performance pass mới.

## Cost / disposition

Reader vẫn synchronous và thực hiện IO mỗi call. Thêm validation/descriptor metadata checks và final absence probe ở legacy path; bound tránh parse payload tùy ý lớn nhưng không loại disk latency. Copy + bounded NUL scan thêm work cho validator. Relative cost low cho normal short IDs/records, có thể moderate theo call frequency/filesystem; chưa benchmark. Không tuyên bố performance win hoặc dùng source guards làm speed measurement.

R2-01: đóng source-level fallback discrepancy của **PXActiveProfileID family**; canonical/legacy source groups vẫn partial vì remaining readers/writers/lifecycle/defaults/cache evidence. R2-02 không có guarantee mới về archive/mirror atomicity; R2-03 chưa hoàn tất active-hook inventory. Manifest chỉ bổ sung reader review notes, giữ statuses/counts/rollout. Bước tiếp theo vẫn là các authority/lifecycle findings còn lại trong bảng closure, không chuyển thẳng sang release.
