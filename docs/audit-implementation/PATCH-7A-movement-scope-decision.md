# Patch 7A — Quyết định phạm vi path movement

Ngày 2026-12-01; source baseline `c8d08d0`. Đây là quyết định phạm vi của Đợt 1, không phải patch sửa simulator. [Trạng thái chương trình](AUDIT-CLOSURE-STATUS-2026-12-01.md) là nơi theo dõi gate hiện hành.

## Quyết định

**DEFERRED_COMPATIBILITY:** giữ nguyên API và implementation path movement trong release candidate hiện tại; không thêm caller/UI/auto-start, không quảng bá path simulation như tính năng đã được hỗ trợ/nghiệm thu. Không sửa nửa state machine bằng một speed guard; không retire selectors dựa riêng vào static absence.

Patch 7 được đóng về **quyết định phạm vi**, không đóng các finding implementation. Nếu cần tuyên bố hoàn tất toàn bộ plan gốc hoặc hỗ trợ movement, phải mở lại và thực hiện hardening/retirement có bằng chứng. Quyết định này không vô hiệu hóa code: caller động vẫn có thể invoke các selectors legacy; các bug dưới đây còn tồn tại khi đường đó chạy.

Lý do chọn giữ compatibility: source chưa cho thấy một activation path sản phẩm, nhưng Objective-C public selectors không có bằng chứng không bao giờ được dùng bởi runtime/external binaries. Xóa implementation lúc này có thể phá caller ngoài repo; viết lại scheduler/path generator sẽ mở rộng scope mà không có workflow sản phẩm cần xác nhận. Trạng thái “không tìm thấy caller” không được đổi thành “đã chứng minh không thể chạy”.

## Bằng chứng activation inventory

Đối soát declarations/implementation, `init`, toàn bộ path methods, defaults key, timer target và call sites trong source Objective-C/Objective-C++/Logos/Swift/JS/HTML; tìm cả tên selector và runtime dispatch/JS bridge tokens. Inventory là source-level, không inspect binary đã cài, không có runtime trace và không chứng minh absence của selector được ghép chuỗi.

| Surface | Bằng chứng tại baseline | Kết luận có giới hạn |
|---|---|---|
| `common/LocationSpoofingManager.h:89–106` | Có public calculate/start/stop/status/ETA methods, `currentPath` và `currentPathIndex` | Là compatibility surface, không phải một private dead function đã chứng minh có thể xóa. |
| `common/LocationSpoofingManager.m:1291–1294` | Overload ba tham số chỉ gọi overload có `startIndex:0` | Self-call, không phải activation từ UI/ctor. |
| `common/LocationSpoofingManager.m:1298–1418` | Overload còn lại generate path và tạo `NSTimer` | Chưa tìm thấy caller ngoài implementation trong source đã tìm; chỉ method này tạo path timer. |
| `common/LocationSpoofingManager.m:1387–1391` | Timer selector `updatePathMovement` | Timer tick phụ thuộc start method đã chạy; không chứng minh timer đang active trên thiết bị. |
| `common/LocationSpoofingManager.m:1468–1471` | Ghi `com.weaponx.pathCurrentIndex` và synchronize | Source tìm được chỉ có writer này, chưa thấy restore/auto-resume reader của key. Không xóa dữ liệu legacy. |
| `LocationSpoofingManager init` | Khởi tạo pin/toggle/scope/variation; không gọi start movement hoặc tạo path timer | Không tìm thấy auto-start tại init. |
| `SecurityTabViewController.m`, `TimeSpoofDetailViewController.m` | Các manager callers tìm được đọc pinned location; không gọi path-start selector | Pinned GPS/timezone là active flow riêng. |
| `TLinkIOSTweak/Tweak.x:4820` và location/sensor helpers | `%init(LocationSpoofing)` vẫn chạy; dùng manager snapshots/projection | Không retire LocationSpoofing group, manager, jitter, sensors hoặc transportation state để xử lý path simulator. |
| Dynamic/JS entry points | Chưa tìm thấy literal path-start dispatcher/JS bridge activation trong source đã tìm | Không loại trừ generated selectors, third-party hooks, dylib cũ hoặc caller ngoài repo. |

Line numbers là anchors của baseline này; khi code thay đổi, tìm lại bằng selector/function. Paths/line ranges trong bảng là inventory, không phải current native execution evidence.

## Finding vẫn mở khi path movement được gọi

| ID / mức độ | Finding theo source | Trạng thái và điều kiện xử lý |
|---|---|---|
| MVT-01 / High | `calculateSimpleMovement` dùng `ceil(distance / speed)` chuyển sang `int`, không validate finite/positive speed hoặc bound point count; nhỏ/zero/nonfinite speed có rủi ro conversion/CPU/memory bất thường | DEFERRED. Nếu hỗ trợ: validate coordinates/speed/time, bounded hoặc lazy generation, allocation failure/caller handling. Không có device reproducer được thu ở Đợt 1. |
| MVT-02 / Medium | `startIndex` được nhận nhưng không gán/validate cho generated path; index cũ có thể được tái sử dụng; semantics waypoint index và generated-point index chưa được định nghĩa | DEFERRED. Phải định nghĩa index contract và test restart/resume/bounds trước hỗ trợ. |
| MVT-03 / High correctness | `updatePathMovement` gọi `stopMovementAlongPath`, stop clear `pathCompletionHandler`, rồi mới kiểm tra/call handler YES | DEFERRED nhưng bug control flow rõ: normal finish làm mất success completion đã lưu. Cần lấy/clear callback một lần và invoke ngoài lock, không chỉ dời một dòng rồi bỏ qua reentry. |
| MVT-04 / Medium | Timer scheduled trên caller run loop, không có thread/run-loop admission; manager/timer giữ nhau khi chạy, cleanup phụ thuộc stop | DEFERRED potential lifecycle/thread risk. Cần scheduler/ownership/cancel/dealloc contract và test background/no-run-loop/restart; không khẳng định đã quan sát leak singleton trên device. |
| MVT-05 / Medium | Notifications/completions, path generation và defaults synchronize nằm trong `@synchronized(self)`; tick persist mỗi giây | DEFERRED reentry/latency risk. Cần callback ngoài critical section, generation admission và bounded/coalesced persistence theo behavior được chốt; không tự giảm tần suất làm đổi resume semantics. |
| MVT-06 / High potential memory/type risk | Waypoint `NSValue` gọi `getValue:&CGPoint` không kiểm `objCType`/size; dictionary scalar types và unsupported waypoint classes chưa validate đầy đủ | DEFERRED. Nếu hỗ trợ: explicit accepted types/size/finite checks, reject malformed inputs trước state/timer/side effects. Chưa có unsafe-write crash reproducer của actual Foundation/device. |

Các mức độ trên áp dụng **khi đường path được invoke**, không phải bằng chứng user hiện đang gặp những lỗi này. Không gộp các lỗi arithmetic/heading/active scope khác của manager vào trạng thái deferred chỉ vì cùng file.

## Phạm vi được giữ bắt buộc

Active pinned GPS enable/disable, scope checks, jitter/position variations, transportation-mode state dùng cho active snapshots, concrete delegate interception, projected heading/region/geocoder và location/sensor consumers vẫn thuộc R2/R3. Không đổi source paths, defaults keys, manager init, constructors, timer policy, hook surface, build/dependencies hoặc Objective-C public API trong Đợt 1.

Không có claim giảm CPU/memory từ quyết định tài liệu này: legacy implementation vẫn được compile/link theo baseline; không chạy timer mới, không xóa binary footprint.

## Reopen triggers và hướng triển khai sau đó

Mở lại trước khi ký candidate nếu tìm thấy UI/service/JS/API caller thực sự, runtime trace/installed binary gọi path start, product requirement cần route simulation hoặc một regression trong supported flow liên quan path state. Evidence xuất hiện thì chuyển item từ deferred sang mandatory, không dùng scope decision để bỏ qua crash đang reachable.

Nếu có nhu cầu sử dụng, triển khai toàn bộ input/index/generation/scheduler/callback/persistence state machine kèm native tests. Nếu muốn retire, cần inventory public/dynamic/installed consumers và migration/compatibility contract rõ; không xóa manager cùng active hooks. Hai hướng này là task riêng, chưa được triển khai trong Đợt 1.

Đã chốt: giữ legacy, hoãn hardening/retirement, không nhận hỗ trợ path movement trong candidate này. Native/device behavior và MVT-01…06 chưa được ký pass.
