# Kế hoạch tối ưu backup và restore trên iOS

Rà soát trên cây mã nguồn đang làm việc, HEAD `8f4ff0e`. Đây là đề xuất triển khai. Các con số về lượt đọc và lệnh bên dưới được suy ra từ mã. Chưa có số đo thời gian trên thiết bị.

**Ưu tiên sửa cách RRS xác định thành công, sau đó giảm công việc chẩn đoán và duyệt thư mục.** Chỉ thay đổi cơ chế đọc archive khi số đo trên thiết bị cho thấy đây là phần chiếm thời gian đáng kể. Giữ nguyên định dạng backup và phạm vi dữ liệu người dùng đã chọn.

## 1. Chi phí hiện tại

| Luồng | Bằng chứng trong mã | Tác động cần đo |
|---|---|---|
| Backup | `AppDataBackupManager.m:2168–2193, 2273–2284, 2881–2892, 2915` gọi `PXDebugRun` đồng bộ trong tác vụ nền. Mỗi dòng log lại mở hoặc tạo tệp tại dòng 536. | Với một lượt thành công theo đường đi thông thường có 15 lệnh chẩn đoán cơ sở, thêm 2 cho mỗi App Group tìm được và 1 nếu có tệp Keychain. Hai lần `du` quét cả container và thư mục Library nằm bên trong. |
| Tạo tar | `AppDataBackupManager.m:992–1058, 1143–1269` có hai enumerator và hai lượt `lstat` khi cây không có link. Khi cần xử lý link, có thể phải sao chép cả cây vào vùng riêng và kiểm tra lại. | Nhiều tệp nhỏ làm tăng chi phí tra cứu metadata. Một link trong cây lớn có thể làm tăng dung lượng tạm. |
| Restore dữ liệu chính | `PXBackupArtifactVerifier.m:553–586, 1121–1141`, `PXBackupArchiveValidator.m:1712–1867`, `AppDataBackupManager.m:3445–3506`, `PXMainDataStaging.m:925–1249`. | Tính SHA-256 tệp nén, đọc và tính lại SHA-256 khi kiểm tra gzip/tar, rồi tar đọc để giải nén. Cây đã giải nén được đọc và băm hai lần, trước và sau khi dừng app. |
| Restore sau kiểm tra | `AppDataBackupManager.m:3205–3224, 3392–3393, 3479, 3566–3572, 4563–4602`. | Có 10–13 lệnh chẩn đoán trên đường thành công, thêm lượt duyệt đệ quy để đặt quyền sở hữu khi điều kiện cho phép. Đo riêng thời gian app phải dừng. |
| Danh sách | `AppDataBackupRestoreViewController.m:1300–1350` đọc lại tới 10 manifest để lấy tiêu đề. `TLinkIOSViewController.m:8121–8156, 8199–8244, 8257–8281, 8346–8358` quét nhiều profile và đọc metadata đồng bộ. `PXRRSManagerViewController.m:454–485, 752–761` lọc lại danh sách khi dựng từng ô và khi tìm NEXT. | Mở màn hình và cuộn có thể chậm dù tác vụ chính chạy nền. Với N bản và K ô, lọc lại có thể tốn O(N × K) khi đang lọc theo profile hoặc tìm kiếm. |

Với **một archive dữ liệu chính** có C byte nén và U byte nội dung tệp thường, đường thành công không thử lại đọc xấp xỉ **3C + 2U** byte nội dung qua các bước nêu trên, ngoài việc ghi U khi giải nén. Đây là lượng đọc logic, chưa tính metadata, cache hệ điều hành, thành phần tùy chọn và giao dịch. Gộp hai bước kiểm tra tệp nén chỉ có thể tiết kiệm khoảng C byte đọc và một lần băm C. Khi U lớn hơn nhiều so với C, cần đo trước khi chọn hướng này.

## 2. P0 — Bảo đảm khôi phục đúng và báo đúng kết quả

### 2.1. Dùng chung cách phân loại kết quả

- `AppDataBackupManager.m:4544–4561, 4604–4609` có đường trả `completion(out, nil)` sau khi đã ghi nhận một thành phần thất bại. Màn hình trực tiếp phân loại bằng `PXRestoreAlertOutcomeForResult` tại `AppDataBackupRestoreViewController.m:619–643`. RRS chỉ xét lỗi hoặc kết quả rỗng tại `TLinkIOSViewController.m:8324–8333, 8423–8446`. Restore nhanh còn suy ra thất bại từ tiền tố chuỗi cảnh báo tại dòng 8284.
- Dùng một bộ phân loại có kiểm tra tính hợp lệ của `PXRestoreResult`. Ưu tiên hiển thị rollback chưa hoàn tất, rollback đã hoàn tất, lỗi thực thi, lỗi thành phần, thành công có cảnh báo và thành công. Giữ thông tin những thành phần đã commit. Bỏ phụ thuộc vào nội dung chuỗi cảnh báo.
- Chỉ cập nhật `restoreAt`, `restoreCount` và thực hiện bước sau thành công khi kết quả hợp lệ, không có lỗi, không có thành phần thất bại, không có rollback chưa hoàn tất và `allRequestedComponentsSucceeded` đúng. Hiển thị riêng cảnh báo. Với lô nhiều app, lưu kết quả từng app, chỉ tiến chỉ số chung khi cả lô thành công. Dừng lô nếu rollback chưa hoàn tất, giữ bằng chứng phục hồi.

### 2.2. Chỉ tiến NEXT sau khi hoàn tất

`PXRRSManagerViewController.m:1078–1083` gọi `onSaveAndRestore` rồi tăng chỉ số ngay. `TLinkIOSViewController.m:8373–8376` lưu chỉ số xuống thiết bị trong khi bước lưu trước restore vẫn có thể thất bại tại dòng 8395–8406.

1. Truyền kết quả cuối từ bước lưu và restore về điều phối viên qua callback gọi đúng một lần. Chặn nhấn lặp trong khi chờ.
2. Ghi nhớ profile đích, bundle, định danh bản đã chọn và thứ tự tại thời điểm xác nhận. Khi tạo thêm bản mới trong bước lưu, giữ nguyên bản đã chọn. Không dùng chỉ số trên danh sách vừa thay đổi để chọn lại.
3. Khi thành công, ghi nhận đúng một lần vào profile đã bắt đầu tác vụ rồi tải lại danh sách. Khi hủy hoặc lỗi, không tiến chỉ số. Chỉ sắp thứ tự ở một nơi. Hiện chế độ mới nhất trước vừa sắp giảm dần ở `TLinkIOSViewController.m:8151–8155` vừa đảo chỉ số trong `nextEntry`. Với ba bản A, B, C theo thời gian tăng dần, NEXT đầu tiên phải chọn C khi mở lại chế độ mới nhất trước và chọn A khi mở chế độ cũ nhất trước.
4. Với chuỗi lưu rồi reset, giữ chốt `savedCount == apps.count` và kiểm tra metadata đã lưu. Phân biệt bản đã công bố với bản đủ dữ liệu để xóa nguồn. `PXBackupArtifactPolicy.m:39–63` cho phép thiếu một số thành phần. Đề xuất dừng trước reset nếu thành phần đã chọn có dữ liệu nhưng sao lưu thất bại hoặc chưa chứng minh được độ đầy đủ. Phân biệt với trường hợp nguồn thực sự không có dữ liệu. Đây là thay đổi chính sách cần kiểm thử riêng.

### 2.3. Chỉ cho chọn bản đã công bố

`allRRSBackupDirectories` chỉ kiểm tra thư mục và sự tồn tại của manifest trước khi `rrsEntries` đọc nội dung. Ở giữa lúc ghi manifest và công bố tại `AppDataBackupManager.m:2910–2947`, thư mục tạm có thể đã có manifest hợp lệ. Danh sách RRS có thể hiển thị bản này. Luồng xóa cũng nhận đường dẫn từ danh sách.

- Dùng chung quy tắc của `PXBackupDirectoryDiscovery.m:189, 453–510` cho từng cặp thư mục gốc và bundle. Loại thư mục tạm, kiểm tra tên công bố, quyền, bundle, phiên bản và định danh tệp. Kiểm tra lại trước restore hoặc xóa. Không xóa nguồn đang được sử dụng. Phân biệt lỗi đọc danh sách với danh sách trống.
- Restore nhanh phải truyền bundle người dùng đã chọn vào manager và từ chối nếu manifest đổi bundle. Hiện tại dòng 8317–8324 lấy lại bundle đích từ chính manifest. Với RRS đơn, đối chiếu bản đã xác nhận và phạm vi dữ liệu, giữ xác nhận khác profile hoặc Legacy. Đọc lại khi thực thi, không dùng cache giao diện để cấp quyền.
- Chốt profile nguồn một lần cho mỗi backup và suy ra thư mục từ cùng giá trị. Hiện dòng 1833–1834 và `_backupRoot` tại dòng 1717 đọc profile hai lần. Nếu profile hoặc đích thay đổi, dừng trước khi ghi nhầm. Vẫn cho phép restore khác profile đã được xác nhận.

## 3. Thứ tự tối ưu hiệu năng

| Đợt | Thay đổi và phạm vi | Điều kiện nghiệm thu |
|---|---|---|
| P1a | Đặt đo thời gian từng bước trước khi tối ưu. Tắt mặc định các khối chẩn đoán nặng ở cả hai chiều, kể cả phần dựng chuỗi, phân giải đường dẫn chỉ phục vụ log và ghi tệp vào thư mục backup. Nếu bật chẩn đoán, giới hạn dung lượng và lưu riêng. | Chế độ thường không gọi `PXDebugRun`. Giữ lỗi, cảnh báo, kiểm tra metadata và Library sau restore tại dòng 4585–4600, cùng toàn bộ nhật ký giao dịch. |
| P1b | Gộp quét hard link và symlink thành một lượt trên mỗi cây cần kiểm tra. Mỗi entry dùng một `lstat`, không đi theo link. Giữ hai trạng thái độc lập, kể cả trạng thái chưa xác định khi duyệt lỗi. | Cây sạch chỉ quét một lần trước tar. Giữ xử lý riêng cho GNU tar và BSD tar, bản sao riêng khi cần, xác minh lại sau xử lý và cleanup. Không suy ra cây sạch khi duyệt dở. |
| P1c | Mở rộng discovery để trả kèm tóm tắt bất biến từ manifest đã kiểm tra. Đọc trên hàng đợi nền, ưu tiên profile hiện tại ở RRS, chỉ tải tất cả khi cần. Chụp metadata RRS một lần cho mỗi lần tải. Lưu danh sách đã lọc tới khi dữ liệu, profile, phạm vi, thứ tự hoặc truy vấn đổi. | Không quét hệ thống tệp trên luồng giao diện. Không lọc lại theo từng ô. Bỏ kết quả tải cũ khi người dùng đổi profile, tìm kiếm, thêm hoặc xóa bản. Giữ thứ tự, giới hạn 10 ở màn hình trực tiếp và quy tắc Legacy riêng của từng màn hình. |
| P2a | Đếm lần tar thử lại. Hiện tạo và giải nén đều có thể thử lại sau mã thoát khác 0 tại `AppDataBackupManager.m:1239–1260, 1396–1448`. Kiểm tra trước khả năng hỗ trợ cờ bằng dữ liệu mẫu cục bộ, lưu theo định danh binary trong phiên. | Chỉ dùng phương án tương thích khi xác định thiếu hỗ trợ. Hết dung lượng, lỗi đọc, timeout hoặc nguồn đổi phải báo lỗi. Nếu thử lại, dùng đầu ra hoặc vùng giải nén sạch và giữ quy tắc loại trừ. Kiểm tra xattrs, ACL và quyền sau round-trip. |
| P2b | Dùng số byte tệp thường và số entry mà validator đã tính để ước lượng dung lượng tạm theo volume. Tính cả các App Group phải staging cùng lúc, vùng sao chép khi xử lý link và chi phí journal. Cập nhật tiến độ theo pha với tần suất giới hạn. | Phát hiện sớm khi chắc chắn thiếu chỗ. Không quét thêm bằng `du`. Vẫn xử lý hết dung lượng giữa chừng và kiểm tra cleanup, rollback. |
| P3 | Nếu đo được chi phí đáng kể, thử nghiệm phối hợp verifier và archive validator trên cùng descriptor, một luồng đọc tính SHA-256 và kiểm tra gzip/tar. Tệp ngoài tar vẫn qua verifier. | Chỉ tạo kết quả đã xác minh khi cả hai kiểm tra hoàn tất. Giữ đối chiếu checksum, kích thước, định danh trước và sau, giới hạn giải nén, từ chối dữ liệu thừa, kiểm tra lại nguồn khi chuyển sang giải nén. Không giải nén vào đích thật. |

**Giới hạn cho P3.** Hiện checksum được kiểm tra trước khi phân tích archive. Đọc gộp sẽ khiến parser nhận dữ liệu chưa đối chiếu xong. Chỉ áp dụng khi chứng minh được giới hạn CPU, bộ nhớ, thứ tự báo lỗi và mức bảo vệ tương đương. Nếu chưa đạt, giữ đường cũ. Giữ cả hai lần băm cây staging vì chúng phát hiện thay đổi giữa hai thời điểm. Không thay bằng so sánh kích thước hoặc thời gian sửa tệp.

Chưa chạy song song các thao tác ghi. Khóa backup theo thư mục gốc và bundle không bao trùm mọi đích dùng chung. Giữ giao dịch dữ liệu chính, giao dịch theo lô App Group và các giao dịch tùy chọn độc lập. Không chạy Clear trước restore. Không bỏ `fsync`, nhật ký, kiểm tra quyền hoặc cleanup để cải thiện chỉ số. Tham chiếu [hợp đồng tương thích và an toàn](COMPATIBILITY-AND-SAFETY.md).

## 4. Đo và quyết định phát hành

**Đo trên thiết bị thử nghiệm với dữ liệu tổng hợp.** Dùng đồng hồ đơn điệu, mã tác vụ ngẫu nhiên và bộ đếm theo pha. Không thu đường dẫn, tên tệp, nội dung, thông tin tài khoản hay đầu ra helper. Đo tổng thời gian từ lúc bấm đến khi có kết quả, thời gian app phải dừng, thời gian chờ giao diện, CPU, bộ nhớ đỉnh, dung lượng tạm đỉnh, số lần chạy lệnh, số byte đọc/ghi và số lần thử lại.

- Backup đo riêng khóa và dọn vùng cũ, phân giải nguồn, kiểm tra link, sao chép tạm, tar, xác minh artifact, ghi manifest và công bố.
- Restore đo riêng xác minh artifact, kiểm tra archive, giải nén, hai lượt kiểm tra staging, giao dịch từng thành phần, đặt quyền, kiểm tra cuối và cleanup. Tách thời gian lưu trước restore khỏi thời gian restore.
- So sánh bản gốc và từng thay đổi trên cùng thiết bị, bản iOS, loại tar, tùy chọn và dữ liệu. Luân phiên thứ tự chạy, ghi trạng thái nhiệt và dung lượng trống. Tách lần đầu khỏi lần lặp. Chạy thử 5 cặp để chọn hướng, dùng ít nhất 30 cặp cho kịch bản quyết định phát hành và báo p50, p95 cùng số lần lỗi. Không loại lần lỗi khỏi báo cáo.

| Dữ liệu hoặc sự cố | Kiểm chứng |
|---|---|
| 50.000 tệp 4 KiB và một tệp 1 GiB, tách dữ liệu dễ và khó nén | Đối chiếu cây nguồn hợp lệ với cây đã restore bằng đường dẫn tương đối, loại, SHA-256, thư mục rỗng, quyền và metadata theo chính sách. Kiểm tra app thử nghiệm đọc được dữ liệu. |
| 0, 1 và nhiều App Group, link, lỗi duyệt, nguồn thay đổi | Không sửa nguồn, không đi theo symlink, khôi phục đúng nội dung hard link theo chính sách. Không mất dữ liệu của đích khác. |
| 10, 100, 1.000 bản ở nhiều profile, Legacy, bản tạm có manifest, bản đổi sau xác nhận | Chỉ hiện đúng bản đã công bố. Kiểm tra bộ lọc, NEXT hai chiều, giới hạn khoảng, đổi profile khi đang tải và xóa trùng lúc restore. |
| Backup v2, v3, v4 hợp lệ, v5, sai bundle, sai checksum, gzip bị cắt, cây staging bị đổi cùng kích thước | Bản mới vẫn ghi v4 revision 2. Đọc v2–v4 hợp lệ. Từ chối dữ liệu hỏng trước khi thay đổi đích tương ứng. |
| Hết dung lượng, dừng tiến trình giữa các pha journal, lỗi thành phần sau khi dữ liệu chính đã commit | Không công bố bản dở. Xác minh phục hồi sau khởi động lại, trạng thái từng giao dịch và bảo toàn bằng chứng nếu rollback chưa xong. |
| Lưu trước restore thất bại, kết quả có lỗi thành phần dù lỗi ngoài rỗng, chỉ có cảnh báo, nhấn hai lần, một app lỗi trong lô | Không báo thành công sai, không tăng chỉ số sai, không tự khởi động lại giao diện khi thất bại. Thành công có cảnh báo vẫn cho biết phần bị thiếu. |

**Ngưỡng đề xuất ban đầu** là giảm ít nhất 15% p50 trên kịch bản mục tiêu của từng tối ưu, p95 ở các kịch bản còn lại không tăng quá 5%, bộ nhớ và dung lượng tạm đỉnh không tăng quá 10%. Với danh sách, đo thêm thời gian đến khi tương tác được và số lần chặn luồng chính trên 50 ms. Hiệu chỉnh ngưỡng sau khi biết độ nhiễu của thiết bị. Mọi sai khác dữ liệu ngoài chính sách, báo thành công sai hoặc hồi quy rollback đều chặn phát hành dù tốc độ tăng.

## 5. Bằng chứng hiện có và việc còn lại

Đã chạy trên Windows ở cây mã nguồn nêu trên.

| Lệnh Python | Kết quả |
|---|---|
| `scripts/audit_backup_restore_hardening.py` | Đạt 3000/3000 kiểm tra tĩnh |
| `scripts/audit_backup_restore_hardening.py --self-test` | Đạt 55/55 kiểm tra của công cụ audit |
| `tests/backup-restore-hardening/generate_archive_fixtures.py --self-test` | Đạt 86/86 kiểm tra bộ tạo dữ liệu mẫu |
| `scripts/test_security_ui_logic_static.py` và `scripts/test_phase9_web_cellular_backup_static.py` | Đạt cả hai bộ kiểm tra tĩnh |

Các kết quả trên chưa chạy mã Objective-C của validator và giao dịch. Khi triển khai, chạy thêm `PXArchiveFixtureHarness.m` và `PXTransactionFaultHarness.m` theo [workflow iOS](../../.github/workflows/build-ios-arm.yml), bổ sung kiểm thử callback RRS, chạy round-trip và đo hiệu năng trên thiết bị. Tách từng đợt thành thay đổi độc lập để có thể hoàn tác phần tối ưu mà vẫn giữ bản sửa tính đúng đắn.
