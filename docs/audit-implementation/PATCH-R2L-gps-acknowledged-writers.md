# R2L — GPS acknowledged writes / receipt adoption / TargetRegion feedback

Ngày 2026-12-02; baseline `fda8975f04b7e9b6b256e1b53670bf535ce8f76d`, working tree sạch, đã gồm R2J/R2K. Không tự suy ra native/device pass từ commit mới. [Closure status](AUDIT-CLOSURE-STATUS-2026-12-01.md) vẫn PARTIAL / release NOT_READY.

## 1. Findings / changes

| ID / severity / certainty | File + function; vấn đề / reproduce / impact | Implementation |
|---|---|---|
| R2L-01 / High / confirmed source correctness defect | `common/LocationSpoofingManager.m.enableSpoofingWithLatitude:longitude:`, disable/toggle commands: RAM/cache được đổi trước source write, các void save helpers chỉ log lỗi. Write fail vẫn có thể để RAM enabled và phát location-changed như đã lưu. Enable pin còn dùng hai RMW writes riêng cho pin và toggle. | Thêm verified BOOL/error overloads, giữ legacy void selectors làm wrappers. One pin+toggle patch, verified source receipt trước RAM/cache adoption. Unverified write không đổi manager state hoặc phát success notification. Đây là failure behavior change có chủ đích; legacy void caller nhận log, caller cần outcome dùng BOOL API. |
| R2L-02 / Medium / confirmed concurrent lost-update pattern | Manager save-pin/save-toggle và `SecurityTabViewController.applyTargetRegionResponse:` đọc cùng plist rồi write riêng, có thể overwrite unrelated fields hoặc patch của writer khác. | `common/PXGPSPreferencesWriter.h/.m`: một process-local gate serialize frozen patch → real decoder → merge existing keys → atomic write → whole-candidate read-back. Chỉ hai GPS keys/removal pin được phép; unrelated existing keys được giữ. Cả manager và TargetRegion dùng boundary này. Không claim cross-process cooperation. |
| R2L-03 / Medium / confirmed misleading feedback | TargetRegion bỏ qua BOOL của `writeToFile:` nhưng vẫn trả “Pinned”; invalid/corrupt source còn có thể bị thay bằng empty map. | GPS failure trả `success=YES` cho acknowledged **primary security commit**, `gpsCommitted=NO` và “Region saved; GPS update failed. Try syncing again.” Security notifications vẫn publish; không fabricate rollback hoặc report fully pinned. Malformed GPS source fail closed, không repair/clobber. GPS helper dùng configured PXPreferences path như manager. |
| R2L-04 / Medium / potential stale adoption | Sau source acknowledgement, owner A có thể chờ rồi adopt RAM sau một GPS write attempt B mới hơn. Read-back fail của B không chứng minh file còn bytes của A. | Opaque receipt mang immutable settings + process-local generation. Mỗi valid attempt vào writer gate advance atomic version **trước I/O**, kể cả attempt về sau unverified. Manager check current receipt dưới state monitor trước adoption; check không lấy writer gate. Stale command trả NO với `gpsVerified=YES` trong error, không claim file rollback. |
| R2L-05 / Medium / potential reentry/lock/lifetime issue | Serialize bằng lock mà vẫn cho nested writer hoặc gọi notification/adopter trong gate có thể deadlock/overwrite. Strong source/request roots qua exceptions có thể outlive call dưới plain ARC. | TLS command/write guards reject same-thread preparation reentry trước lock; named finally unlock và drop roots/parameters sau gate. Writer không gọi manager/adopter/notifications. Manager chỉ vào state monitor sau writer return; observers chạy sau adoption/gate release. Retired pin/snapshot roots drop ngoài own monitor. |

Repro fixtures dùng missing parent để write fail, malformed root để fail trước overwrite, injected verify exception sau actual rename, source-only newer write ở clock/adoption checkpoint và concurrent patch burst. Chưa có native/device reproducer mới được execute ở máy Windows.

## 2. Acknowledgement / ordering contract

- Request values/removal list được immutable-detach trước gate; typed pin/toggle validation giữ NSNumber/NSString legacy conversions và additional pin metadata. Invalid keys/removals/coordinates fail trước source I/O. 64 MiB post-serialization caps tương ứng shared decoder limit; không phải hard bound trước allocation/serialization cho arbitrary caller graphs.
- Missing source được decoder biểu diễn empty dictionary; malformed/unreadable/nonregular source bị từ chối. Không tự tạo parent/repair permissions/defaults/migrate path. Candidate merge giữ unrelated fields; no-op vẫn có receipt/adoption barrier nhưng không rewrite file.
- [Apple NSDataWritingAtomic](https://developer.apple.com/documentation/foundation/nsdata/writingoptions/atomic?language=objc) dùng auxiliary file rồi replace. Patch thêm read-back equality; **không thêm journal, fsync durability, descriptor-held namespace protection hoặc multi-file transaction**. Binary plist output được in-repo Foundation decoders hỗ trợ. External raw/cfprefsd writers và pathname replacement vẫn ngoài same-process gate.
- Receipt chỉ được tạo sau verified equality. Nil nghĩa unverified, **file có thể đã đổi** nếu fail sau rename. Attempt version được advance dù read/verify thất bại, nên receipt cũ không được dùng như rollback proof. Invalid request bị reject trước gate không supersede owner. Version là private in-memory stream, không thêm key vào plist hay runtime source commit marker.
- `PXGPSWriteReceiptIsCurrent` kiểm exact class + atomic scalar version. No writer lock/I/O tại state monitor; writer body không acquire manager. Newer attempt xảy ra sau checkpoint không bị check YES trước đó revoke. Đây là cooperative process-local adoption checkpoint, không phải security capability hoặc global newest-value guarantee.
- New verified pin command cập nhật memory, cache epochs/snapshot rồi emit local notification sau receipt check. Disable giữ toggle policy; toggle-off giữ pinned memory; toggle-on lấy pin từ **acknowledged file map**, không từ positive cache có thể cũ. Snapshot reuse/jitter/model của toggle-on vẫn giữ source-match behavior. Observer exception không negate source/RAM ack và không retry delivery.
- Persistence-only `saveSpoofingLocation:error:` / `saveSpoofingToggleState:error:` giữ nghĩa source-only: không tự enable hoặc propagate RAM đến mọi manager instance. TargetRegion cũng không instantiate/update global manager. R2K positive cache/known memory và in-flight readers của các instance khác chưa có global invalidation; file-only write có thể chưa phản ánh ngay trong live projection. Đây vẫn là mandatory live-update/invalidation work, không được receipt API đóng thay.
- Failure policy so với R2K được cập nhật: explicit commands giữ **last acknowledged RAM state** nếu ghi thất bại. Disable thất bại có thể vẫn đang active và BOOL/error báo điều đó. Failure sau own verified write nhưng trước/currentness adoption có `gpsVerified=YES`; không suy NO thành “chưa ghi file”. Caller dùng void compatibility API chỉ có diagnostic log như API cũ.
- Source write order được xác định tại gate admission, không theo thời gian UI call bắt đầu hoặc fairness guarantee. Notifications/feedback có checkpoint riêng; một already-admitted observer callback có thể hoàn thành sau reentrant newer command. Không giữ lock qua application observer để cố tạo global delivery order.

## 3. TargetRegion flow / compatibility

Primary security source commit → IPStatus compatibility cache → verified GPS patch → existing three security notifications → structured result → existing main completion. Primary failure vẫn suppress các downstream steps. GPS failure không revoke primary receipt và không tắt switch đã được primary enable; UI cho biết secondary failure. Request endpoint, timeouts, cancellation/latest-token/worker order/weak owner và callback cardinality không đổi.

Normal `Pinned CC (timezone)` feedback giữ khi GPS acknowledged. Physical GPS path nay theo PXPreferencesPath như manager, thay hardcoded /var string; actual RootHide aliases/permissions cần R3. Không thay injected bootstrap/prime/admission, filter, dependency, control/postinst, ARCHS, hooks hoặc additional observer/polling.

Legacy movement methods/timer/start caller byte-identical. Pin command failure semantics được harden cả khi legacy caller gọi void wrapper; không tuyên bố sửa route simulator, cancellation/completion hoặc mọi outer monitor. Writer không gọi manager trong gate nên không thêm owned writer→manager lock edge; cold caller tự giữ manager monitor, gồm deferred path engine, vẫn có thể giữ monitor xuyên synchronous writer I/O.

## 4. Performance / memory

All writer APIs là cold commands. Pin+toggle enable dùng một combined patch thay hai writes; expected relative storage saving **low/moderate**, chưa đo. Read-back và immutable request/candidate preparation thêm reads/serialization: single-key write có **moderate** extra work, large plist/cold storage có thể **high** latency/peak allocations. No-op tránh rewrite nhưng vẫn decode/verify. Không gọi writer từ hot getters, không thêm queue/polling/network.

One NSLock được init lazy, tồn tại process lifetime. Atomic version không giữ latest receipt/settings graph toàn process; caller giữ receipt trong thời gian cần checkpoint. Named request/data/maps/receipt/parameters được finally cleanup sau unlock. Không claim every Foundation hidden temporary/caller graph exception-safe; selected weak lifetime tests chạy trong hai ARC modes khi có macOS CI.

## 5. Verification / preservation

New `scripts/test_gps_preferences_writer.py` / `tests/PXGPSPreferencesWriterTests.m`: include nguyên production writer module, chỉ namespace read checkpoint wrapper vẫn gọi actual decoder. Real Foundation/NSLock/atomics/SourceStore/Publisher/temp files, four rootful/RootHide × plain-ARC/ARC-EH lanes. Cases: whole pin/toggle patch, unrelated keys, malformed existing source, invalid patch/no effects, no-op/removal, input detach, reentry, write fail, read-back failure after disk changed, old receipt invalidation, selected roots after pool drain, reusable gate và 32 concurrent pin/toggle patches.

Existing GPS manager fixture mở rộng verified methods, link actual writer và kiểm failure RAM/notification suppression, combined patch, newer receipt rejection và observer exception after ack. Former cold reentry oracle được đổi từ hot-reader callback sang command clock checkpoint: nested command nay **explicitly rejected**, không giả nó là newer accepted intent. R2K typed/zero/TTL/source-race/native metadata cases giữ nguyên.

TargetRegion fixture link actual writer + decoder, thêm malformed-GPS partial-feedback case, giữ primary failure/latest request/toggle/lifetime assertions. Static raw-write spelling được đổi sang shared writer call; không bỏ ordering/primary failure invariant. Affected recipe captures: **10 compile + 14 run calls** (writer four pairs, manager four pairs, TargetRegion two compiles × three runs), chỉ capture trên Windows.

Local:

- **88/89 Python + 5/5 Node pass**. Only known failure: Keychain Git Bash `/c/Users/ADMIN: Permission denied` (4 failures, 1 error, 1 skipped), không disable gate.
- Source hardening/RootHide static/build/package gates và metadata negative controls 6/6 pass; new source/CHECK, **21 negative controls**, exact expanded manager/UI fragments, recipe capture và diff checks pass.
- Manager chỉ đổi sáu legacy command wrappers, thêm bảy verified helpers, private guard/enum/declarations/import; reader/one-map init/model/jitter/RNG/sensors/movement giữ byte-identical. UI ngoài apply + path helper/import byte-identical. Public header chỉ thêm verified overloads, giữ old selectors; **472 baseline code/test/workflow files khác unchanged**. CI/release và hai existing fixtures/scripts được cập nhật có chủ đích.
- Manifest vẫn 19 sources / 25 writers / statuses / `4C.2H5S-partial`; GPS reason note thêm writer evidence, **không enrollment runtime schema**. Local artifacts `%TEMP%/px-r2l-checks`.

**Chưa native compile/run, Logos/Theos hoặc iOS/rootful/RootHide/performance pass mới tại Windows.** Compile recipes, source gates và test counts không phải device/runtime proof. R3 cần gắn logs/artifact/lane với combined candidate commit, gồm install/upgrade, file owner/permission/path và actual callback behavior.

## 6. Remaining priorities

R2L writer acknowledgement và cooperative patch/adoption boundary IMPLEMENTED; toàn active GPS vẫn PARTIAL. P1 tiếp theo: live pin/toggle/restart/invalidation giữa file-only writers/manager instances và manager/sensor state tuple. Cross-process/legacy/raw writer coordination, secure/durable storage semantics và broader TargetRegion post-commit callback exceptions vẫn mở; không claim whole Reset/GPS workflow atomicity.

R2-01–03/R3/R4 và release NOT_READY giữ nguyên. Movement 7A DEFERRED_COMPATIBILITY, Backup/Restore roadmap và synchronous RootHide cold bootstrap không thay đổi.
