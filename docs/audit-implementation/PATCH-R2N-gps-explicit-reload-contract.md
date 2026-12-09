# R2N — GPS explicit reload / app-reopen contract

Ngày 2026-12-09; baseline `b80c1ee`, working tree sạch, đã gồm R2L/R2M. Không có native/build confirmation mới cho candidate được suy ra từ commit. [Closure status](AUDIT-CLOSURE-STATUS-2026-12-01.md) vẫn PARTIAL / release NOT_READY.

## 1. Findings và quyết định phạm vi

| ID / severity / certainty | File + function; vấn đề và impact | Implementation / disposition |
|---|---|---|
| R2N-01 / Medium / confirmed compatibility/feedback gap | `SecurityTabViewController.applyTargetRegionResponse:` ghi GPS nhưng manager trong app đích giữ state từ init. Không tìm thấy GPS cross-process observer/IPC consumer; local `com.weaponx.locationSpoofingChanged` không có subscriber trong repo. Feedback “Pinned” chưa nói khi nào hook áp dụng. | Chốt behavior đang có: file-only save cần **đóng và mở lại app đích**, hoặc explicit reload được thực thi trong chính process đó. Successful TargetRegion trả `gpsRequiresAppReopen=YES` và thêm “Reopen target apps to apply GPS.” Không tự biến security notices thành GPS IPC, thêm timer/polling/observer hoặc tuyên bố cập nhật live. |
| R2N-02 / Medium / confirmed stale-value bug | `common/LocationSpoofingManager.m`, `commitGPSUpdates:removing:kind:error:`, toggle-on branch: khi file không còn valid pin, `_spoofingEnabled=NO` nhưng `_gpsCoordinateKnown` và tọa độ cũ vẫn tồn tại. Legacy coordinate getters có thể trả pin đã bị xóa. Active snapshot builder đã từ chối khi enabled false; không gọi đây là active hook vẫn spoof pin đó. | Toggle-on luôn gán known/coordinates từ validity của acknowledged map; invalid/missing pin clear known/coordinates và cached model. Valid-pin và ordinary toggle-off preservation giữ nguyên. |
| R2N-03 / Medium / confirmed missing control API; supersession là potential race | Manager có init loader và independent file readers nhưng chưa có public operation nạp lại pin/toggle/cache/RAM cùng một map cho existing instance. Chỉ gọi direct pin reader không cập nhật toggle/known state coherently. | Thêm `reloadSpoofingStateWithError:`: một uncached typed disk map, state/cache epoch checkpoints, coherent adoption và current-model invalidation khi effective state đổi. Không source write/notification. Invalid source/error không adopt và không xóa last acknowledged RAM. Missing file là empty map hợp lệ như decoder đang có. |
| R2N-04 / Medium / potential read/write overlap | Manager epochs không đổi khi source-only save chạy trong lúc reload. Chỉ kiểm self epochs có thể adopt một map cũ sau newer source-only write. Một writer đang ở giữa I/O cũng chưa thể được chứng minh ổn định bằng receipt của operation khác. | Thêm scalar read-overlap epoch trong existing writer: odd trước I/O, even trong finally trước unlock, kể cả failure. Reload reject busy trước I/O và kiểm lại cùng even epoch dưới own state monitor trước adoption. Không lấy writer gate hoặc chờ writer từ manager monitor. |

Không có Critical/High mới được khẳng định trong cohort này. R2N-01 là disposition của freshness contract dựa trên flow hiện có, không phải implementation của automatic cross-process live refresh. Nhu cầu immediate propagation/revocation vẫn cần protocol/design và device evidence riêng nếu đưa vào supported behavior. Movement defer không được dùng để miễn audit active GPS.

## 2. Call-flow inventory / áp dụng

- `PXWriteGPSPreferences` có callers production trong manager commands và TargetRegion. TargetRegion viết combined pin/toggle sau primary security commit; không instantiate/adopt manager ở worker đó.
- Manager `saveSpoofingLocation:error:` / `saveSpoofingToggleState:error:` giữ nghĩa source-only. Uncached `loadSpoofingLocation`/`loadSpoofingToggleState` trả disk values, không tự mutate live manager. Positive pin cache có TTL 15s nhưng known RAM coordinate/toggle không có periodic reload; TTL không phải cam kết live whole-state convergence.
- Active hooks dùng manager state/model; không có direct file update bridge giữa controller process và injected app. Cold init vẫn là cách app mới nhận source map. Reopen means process thực sự khởi tạo lại, không chỉ background/foreground; không tự kill app hoặc respring trong patch.
- API mới gọi được từ cold/control path trong process sở hữu manager:

```objc
NSError *error = nil;
BOOL loaded = [manager reloadSpoofingStateWithError:&error];
// loaded acknowledges this read/adoption checkpoint, not a source write.
```

API **không được tự gọi từ hot hooks, init, notification hoặc timer** trong R2N. Các manager khác không tự refresh. Không dùng lời khuyên reopen để tuyên bố có device parity; permissions/path aliases/source visibility vẫn phải kiểm ở R3.

## 3. Reload / concurrency contract

1. Reject same-thread preference-read/command preparation reentry trước path, clock và I/O. Named roots và TLS được finally cleanup.
2. Capture scalar source epoch; odd/busy trả NO ngay. Capture state + cache epochs dưới own monitor, rồi clock/path/decoder/type conversions chạy ngoài monitor.
3. Một real bounded dictionary read cung cấp pin và toggle. Missing keys được phép; absent file là empty map. Existing NSNumber/NSString conversions và valid zero giữ nguyên. Present malformed pin/toggle bị từ chối, không repair source hoặc drop old RAM để che lỗi. Init permissiveness cũ không được refactor theo policy stricter của explicit API.
4. Trước adoption kiểm self epochs và unchanged even source epoch. Superseded trả error, không rollback hoặc overwrite newer command. Source-only cooperating writes cũng invalidate read checkpoint dù không đổi self epochs. Epoch process-global nên write ở path khác có thể gây conservative rejection; không phải path identity/capability.
5. Adopt toggle/enabled/known/coordinates/cache cùng monitor; bump self epochs để reject old readers. Snapshot chỉ clear khi effective toggle/validity/coordinate đổi. Equal map hoặc metadata-only pin changes giữ current snapshot identity, generation và RNG draws. Generation history không reset. Retired roots được release sau own monitor.
6. API trả YES nghĩa captured map đã được adopt tại checkpoint. NO không có nghĩa disk chưa đổi hoặc mọi state globally frozen: newer owner có thể đã đổi RAM. Read checkpoint không phải verified-write receipt. Sau failed writer đã đóng epoch, explicit reload mới vẫn có thể đọc bytes writer đó đã đổi trước khi verify thất bại; caller đang yêu cầu disk authority, không nhận fabricated write acknowledgement.

External raw/cross-process writers không tham gia epoch. Một immutable map có thể đã cũ khi return nếu external writer đổi file sau read, hoặc cooperating writer bắt đầu sau checkpoint. Không có retry spin, seqlock data read loop hoặc global newest-value guarantee. 64-bit counters không hứa chống wrap qua số lần ghi vô hạn. Caller retry một superseded reload khi phù hợp; API không replay source writes.

Attached CLLocation objects giữ snapshot của logical update cũ; explicit reload chỉ thay current model và subsequent admission. Không đổi per-object history/identity để hứa mọi object sống đều nhận pin mới. Malformed/unreadable source failure có thể để spoofing trước đó vẫn active; caller nhận NO/error để quyết định tiếp, không được hiểu đó là đã disable.

## 4. Regression cases / reproduction

- Stale-coordinate repro: enable valid pin → source-only remove `PinnedLocation` → toggle-on → đọc latitude. Trước fix trả latitude cũ; sau fix inactive/unknown và latitude 0.
- Hai manager khởi tạo cùng map; file-only write combined zero pin + OFF không tự mutate chúng. Explicit reload từng manager lần lượt adopt; new instance đọc persisted map. Ordinary live command vẫn update own RAM ngay sau verified receipt.
- Reload identical map giữ model/generation/RNG. Changed pin làm subsequent snapshot khác và generation tiến tiếp.
- Bad root/pin/toggle, path/read exception giữ old RAM/cache/model và source bytes, trả error; named decoded roots/guard được kiểm sau pool drain.
- Read callback thực hiện newer explicit pin hoặc source-only pin: reload từ chối stale adoption; subsequent explicit retry đọc được map mới. Nested read/command preparation không recurse. Native monitor probe kiểm source callback ngoài own monitor.
- Actual writer fixture kiểm odd busy checkpoint trong read callback; success, read failure, verify failure đều đóng epoch. Invalid pre-admission request không invalidate reader. Reload busy branch dùng controlled getter facade trên actual epoch; không claim đã chạy real simultaneous manager/writer threads từ riêng case đó.

## 5. Performance / memory / compatibility

Không thêm work vào sensor/location hot paths, timer, worker hoặc network. Existing GPS write thêm hai atomic RMW trên cold path; relative cost dự kiến **negligible/low** so với serialization/I/O, chưa benchmark. Explicit reload là synchronous decode/copy/type validation; relative cost **moderate**, có thể high với source lớn/cold storage, nên caller dùng cold/control worker phù hợp. Không giữ own monitor qua I/O, không chờ writer gate; caller tự giữ outer monitor vẫn ngoài guarantee này.

Read epoch chỉ là scalar, không giữ latest source graph hoặc manager registry. Reload có bounded decoder map + copied pin và named retired roots; selected exception lifetime tests không thay full leak proof của Foundation/providers/callers. Header thêm own APIs, không dùng private selector/ABI mới hoặc SDK notification mechanism. Rootful/RootHide dùng cùng implementation, configured path cũ; actual RootHide path/permission behavior chờ R3.

## 6. Verification / preservation

Mở rộng ba existing native fixtures và hai source gates; CI/release đã chạy các suites này nên không thêm duplicate lane. GPS manager extraction hiện 31 exact methods, thêm real decoder read dependency namespace và controlled busy-epoch getter; actual writer vẫn linked. Writer fixture include nguyên production module với read checkpoint wrapper gọi real decoder. TargetRegion giữ existing real-writer/source-store fixture và kiểm reopen feedback, primary-failure suppression và partial GPS feedback.

- Local **89/90 Python +5/5 Node pass**. Only existing failure: Keychain Git Bash `/c/Users/ADMIN: Permission denied`, 4 failures /1 error /1 skipped. Không disable gate.
- Source hardening, RootHide build/package gates, metadata negatives 6/6, **24 new negative controls**, CHECK macro arity, extraction và diff checks pass.
- **10 compile +14 run calls captured**, manager/writer four scheme×ARC pairs mỗi suite, TargetRegion two compiles×three runs. Chỉ recipe capture tại Windows; không có native assertion totals/Theos/device pass mới.
- Hook bodies/transforms/wrappers, all Tweak files, current builder/RNG/sensor tuple, init/readers, movement/path engine, synchronous RootHide bootstrap, ElleKit/filter/package và source transaction engines giữ nguyên. Manager chỉ thêm error helper/reload API và sửa invalid-pin toggle-on branch. Writer chỉ thêm read epoch/exports và begin/finally instrumentation; existing receipt version/verified write pipeline không bị thay authority. UI chỉ đổi result metadata/success advice.
- Scoped raw-byte reconstruction kiểm manager/writer/UI; 477 baseline code/test/workflow files khác unchanged. Manifest chỉ đổi explanatory excluded-source note, không đổi enrollment data. Weak observer trong reload fault tests reset trước inner pool để không tính earlier autoreleased maps thành leak mới.

Manifest giữ 19 source groups /25 writer records, statuses và H5S-partial; GPS vẫn ngoài runtime snapshot schema. R2-01–03/R3/R4 chưa complete. Tiếp theo cần gắn native/package/device evidence với candidate, đối soát remaining source authority và các legacy manager findings; automatic GPS propagation không được ký như tính năng đã có.
