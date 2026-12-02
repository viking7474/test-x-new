# R2C — Shared security reader: lỗi nguồn, key snapshot và conversion

Ngày 2026-12-01; baseline `cd5899e` đã gồm R1/R2A/R2B, working tree sạch trước lượt này. [Bảng closure](AUDIT-CLOSURE-STATUS-2026-12-01.md) vẫn ghi Đợt 2 IN_PROGRESS / release NOT_READY. Không có xác nhận CI/device mới được suy ra từ commit tồn tại.

## 1. Finding và sửa đổi

| ID / mức độ | Source evidence / tác động | Thay đổi |
|---|---|---|
| R2C-01 / High, source-level stale preference fallback | `PXReadSecuritySetting` dùng `dictionaryWithContentsOfFile`, rồi fallback canonical NSUserDefaults suite khi không có value. Canonical corrupt/unreadable và dictionary hợp lệ thiếu key bị nhập làm một; cached legacy YES có thể trở thành enablement khi source bị lỗi. UI, IdentifierManager missing-primary compatibility repair và Fix Version policy có callers của helper này. | Dùng existing `PXReadRuntimeSourceDictionary` để phân biệt valid/absent dictionary với read/decode failure. Nil decoder result trả nil ngay, không tạo/đọc defaults. Không đổi writer hoặc chuyển sang source khác. |
| R2C-02 / Medium, potential mutable-key/reentry boundary | Caller-owned NSMutableString key dùng lại qua snapshot/disk/defaults callbacks; callback có thể đổi key trước lookup. Backend/bundle/NSUserDefaults hook reentry cũng chưa có guard tại shared reader. Chưa có device trace cho thấy custom callbacks như fixture đang xảy ra. | Copy key trước backend preparation; thread-local guard bao toàn raw read; recursive raw read trả nil. Named key/path/dictionary/defaults/view/value roots, finally restore guard và errno. |
| R2C-03 / Medium, potential conversion fault | Scalar helpers chỉ type-check NSNumber/NSString rồi gọi conversion. Hooked/custom provider có thể trả object với converter throw hoặc recursively gọi scalar reader; ordinary decoded Foundation scalars không được coi là đã có lỗi này. | Scalar conversion có guard riêng, catch trả caller default và finally cleanup/TLS/errno restore. Guard riêng cho phép scalar wrapper vẫn thực hiện đúng một raw read. |

Controlled differential case được enroll: ghi canonical bytes không parse được, legacy backend có `enabled=YES`; old live-reader reference trả YES, corrected reader trả nil/NO khi caller default NO. Đây là deterministic fixture reproduction, chưa phải kết quả native/device đã chạy tại Windows.

## 2. Authority / compatibility contract

**Live branch (rootful và RootHide manager):**

1. Canonical dictionary hợp lệ và có key: trả đúng value, kể cả NSNumber false hoặc collection/unsupported scalar. Typed wrappers dùng caller default khi field không phải NSNumber/NSString; không lấy legacy thay cho present invalid scalar.
2. Canonical dictionary hợp lệ nhưng thiếu key, gồm `{}`, hoặc genuinely absent file: giữ fallback **một suite cũ** `com.weaponx.securitySettings`. Không mở rộng sang hai suite mirror khác.
3. Corrupt bytes, empty file, wrong root, unreadable/path error, nonregular hoặc oversized input bị existing decoder từ chối: trả nil, không defaults fallback.
4. Optional backend/key/role exception hoặc raw reentry: trả nil. Scalar conversion fault/reentry trả default của caller. Normal NSString/NSNumber conversions và default values giữ nguyên.

Khác với active-selection R2B: **valid empty security dictionary vẫn cho missing-key compatibility fallback**, vì đó là contract cũ cần giữ. Không đổi sang “canonical file present thì mọi missing key đều OFF”. Nil/error cũng không phải universal OFF: caller default YES vẫn được giữ; không tuyên bố tất cả toggles fail closed.

**RootHide injected branch:** vẫn kiểm cùng bundle ID manager exemption rồi lấy một captured view, đọc field từ view đó. Missing/pending captured view hoặc field không rơi xuống live file/defaults. Không thêm synchronous bootstrap work, operation/queue hop, observer hay prime. Role accessor trong fixture là facade; không phải bằng chứng actual process classification/injection đã pass.

Raw value không được normalize thành boolean hoặc copy thành kiểu khác. Key được detach, còn valid defaults-returned values vẫn giữ alias/type contract cũ. Valid snapshot/disk maps có immutable descendants theo decoder hiện có. Không thêm cache/TTL hoặc đổi source paths, key names, schema, notifications.

## 3. Decoder và boundary chưa giải quyết

Reuse existing `PXReadRuntimeSourceDictionary` là cold/live-file decoder không lấy source ownership, lock hay recover journal. Nó trả `{}` cho absence, nil cho error, immutable dictionary cho valid input. Shared `PXSourceReadPlist` có metadata preflight regular-file/size bound **64 MiB** (`2 * 32 MiB`, cùng helper được dùng cho journal/before-images); không ghi sai thành strict 32 MiB reader như R2B.

Metadata preflight + Foundation data read không pin descriptor/parent namespace và không chống mọi replacement/growth giữa stat và read. Không nâng thành strict IO bound dưới hostile TOCTOU hoặc group snapshot guarantee. Rootful readers vẫn có thể thấy intermediate cooperating multi-file writes vì không tham gia capture gate. Valid missing-key legacy fallback vẫn có thể thấy defaults state khác canonical map. `cfprefsd`/post-commit mirrors vẫn cùng physical preference domain, không được serialize chỉ nhờ source token.

Tất cả security **writers, mutation helper, mirror loops, rollback authority, source commit engine và suite list giữ byte-identical**. Không lén thay publication ordering hoặc miễn các gaps đó. Actual consumers có independent resolvers (`LocaleTimeZoneHooks.LTZSecuritySettings`, IOSVersion security resolver, Theme/AppVersion policy) không tự được migrate bởi patch này; R2-01/R2-03 phải đối chiếu riêng trước full sign-off. Fix Version normal/narrow policy và caller operation boundary không đổi.

## 4. Native fixture và local verification

`test_security_reader_boundaries.py` extract đúng ba public reader bodies và guard declarations; chỉ thay bundle-ID accessor bằng facade. Link **real SourceStore disk decoder**, publisher dependency và **real PXRuntimeReadSnapshot**. Default-suite backend là in-memory facade, không dùng real user preferences; source file nằm trong disposable directory.

Cases bao gồm canonical false vs legacy true; absent file/valid empty map missing-key fallback; malformed root/corrupt/empty bytes; permission/decoder/defaults/role faults; directory/symlink/oversized sparse file; mutable key đổi trong disk/defaults/capture callbacks; raw/scalar reentry và true-outer guard; normal scalar conversions, throwing converter facade và selected pool-drain lifetime; RootHide manager live branch và injected no-live-fallback/pending/missing field/captured-field lifetime.

Bốn compile/run pairs rootful/RootHide × plain ARC/ARC exception cleanup tại `-O0` được nối CI. Existing `test_runtime_security_writers.py --native` vẫn compile/include actual complete store module; scalar aliases trong fixture tiếp tục dùng cùng private guard declarations đã có trước extracted bodies. Không xóa hoặc giảm existing writer assertions.

Local Windows: **80/81 Python + 4/4 Node**, source hardening và RootHide static/package gates pass. Suite Keychain retirement còn lỗi Git Bash `/c/Users/ADMIN` permission như baseline. CHECK arity, exact reader extraction, **14 negative source controls**, four compile/run recipe captures và preservation/diff checks pass. Chỉ capture commands, **không compile/run native trên Windows**; new fixture và existing actual-store security matrix cần macOS CI xác nhận.

R2A/R2B source/fixtures/reports, movement decision, all hook/ctor/bootstrap/read-scope/parser/engine/package/ARCHS và Backup/Restore roadmap giữ nguyên. Không có actual device/performance pass mới.

## 5. Performance và disposition

Live reads vẫn synchronous, một file decode mỗi raw invocation; missing-key vẫn có NSUserDefaults construction/read. Existing bounded decoder thêm path validation/metadata work; key copy và TLS/scalar guards có cost nhỏ theo key, không benchmark. Error path bỏ legacy lookup, nhưng không suy ra whole-app speedup. Không cache để che stale enablement và không claim group-read coherence bằng cách đọc các keys riêng lẻ.

Đóng source-level error-vs-missing discrepancy cho shared security reader family; chưa đóng securitySettings authority/cfprefsd/mirror ordering hoặc mọi independent reader. Manifest chỉ ghi thêm reader evidence và entry points, giữ rollout/counts/statuses partial. R2-01 tiếp tục, R2-02 publication/lifecycle và R2-03 active-hook inventory chưa hoàn tất; release NOT_READY.
