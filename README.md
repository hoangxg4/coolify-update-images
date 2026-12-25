# Coolify Auto-Update Images

Kiểm tra image digest mới trên registry và gọi Coolify API để deploy lại các app/service
đang dùng image đó. Chạy bằng GitHub Actions (cron ngoài hoặc `workflow_dispatch`).

## Thay đổi so với bản cũ

- **Không dùng `regctl` nữa**: dùng `docker buildx imagetools inspect` có sẵn trên runner
  (`ubuntu-latest`), không phải tải binary từ mạng, không cần pin version.
  Digest lấy từ `.Manifest.digest` (fallback: băm raw manifest).
- **Bỏ `apps_state.json.enc` khỏi repo**: state giờ nằm trong GitHub Actions cache
  (`actions/cache`, thư mục `.state/`), không commit gì ngược lại repo, không spam commit,
  không cần `state_pass`. Repo chỉ còn code, `permissions: contents: read`.
- **Log gọn**: mặc định chỉ in các dòng `update ...` (uuid rút gọn) và 1 dòng `summary`.
  Đặt `DEBUG=1` (repo variable `CUI_DEBUG=1`) để xem chi tiết; `DRY_RUN=1` để chỉ in kế hoạch.
- **Đa host**: config có mảng `hosts`, mỗi host có `url` + `token` (hoặc `token_env`).
  State tách theo từng host. Vẫn tương thích kiểu cũ: không khai báo `hosts` thì dùng
  `COOLIFY_URL` + `COOLIFY_TOKEN`.
- **Chỉ update app/service đang chạy bình thường**:
  - App: bỏ qua khi `container_present=false`, status rỗng, không phải `running*`,
    hoặc `running:unhealthy`; bỏ qua cả app `exited/unhealthy`.
  - Service compose: bỏ qua khi service không `running:healthy`, hoặc có component
    (application/database) đang lỗi/không chạy.
- **Không còn deploy lại liên tục**: state rỗng/hỏng không còn làm deploy toàn bộ;
  resource chưa có trong state được ghi mốc (`baseline`) thay vì deploy
  (`missing_policy: "deploy"` nếu muốn deploy luôn). State chỉ ghi khi thực sự đổi.
  `git.mode: "always"` vẫn làm app git deploy mọi lần chạy — script sẽ cảnh báo.

## Config

Copy `config.example.json` → `config.json` (hoặc để trong repo private và dùng
`CONFIG_URL` + `MY_CONFIG_PAT`).

```json
{
  "hosts": [
    { "name": "host1", "url": "https://coolify1.example.com", "token": "..." },
    { "name": "host2", "url": "https://coolify2.example.com", "token_env": "COOLIFY_TOKEN_2" }
  ],
  "registries": [
    { "server": "ghcr.io", "user": "username", "pass": "ghp_..." },
    { "server": "index.docker.io", "user": "username", "pass": "dckr_pat_..." }
  ],
  "git": { "enabled": true, "mode": "commit", "apps": [], "tokens": {} },
  "compose": { "enabled": true, "filter_templates": true, "services": [] },
  "missing_policy": "baseline"
}
```

- `hosts[].token` đặt thẳng trong config (config nên để private), hoặc
  `hosts[].token_env`: tên GitHub secret / env chứa token.
- **Nhiều team trên cùng 1 Coolify URL**: không cần sửa config — đặt thêm secret
  `COOLIFY_TOKEN_2`, `COOLIFY_TOKEN_3`... (tối đa `_9`), script tự thêm host cùng
  `COOLIFY_URL` với token tương ứng. Tên host lấy từ `COOLIFY_TOKEN_<n>_NAME`
  (mặc định `team<n>`), state tách riêng theo tên host. Lưu ý: whitelist
  `git.apps` / `compose.services` trong config dùng chung cho mọi host.
- `registries`: dùng cho `docker login` (ghcr.io, Docker Hub, registry private).
  `index.docker.io` được tự map sang `docker.io` khi login.
- `git.apps`: danh sách uuid app git cần theo dõi (rỗng = tất cả).
- `compose.services`: danh sách uuid service cần theo dõi (rỗng = lọc theo `filter_templates`).
- `missing_policy`: `baseline` (mặc định) hoặc `deploy`.

## GitHub secrets / variables

| Tên | Bắt buộc | Ý nghĩa |
|---|---|---|
| `CONFIG_URL` | không | Raw URL của config (repo private) |
| `MY_CONFIG_PAT` | không | PAT đọc repo config (nếu dùng `CONFIG_URL`) |
| `COOLIFY_URL` | không | Chỉ dùng khi config không có `hosts` (tương thích cũ) |
| `COOLIFY_TOKEN` | không | Như trên, hoặc token cho `token_env: "COOLIFY_TOKEN"` |
| `COOLIFY_TOKEN_2`..`_9` | không | Token của team khác trên cùng `COOLIFY_URL` (tùy chọn) |
| `CUI_DEBUG` (variable) | không | `1` để bật log chi tiết |

## Chạy thử local

```bash
DRY_RUN=1 DEBUG=1 CONFIG_FILE=./config.json bash check_and_deploy.sh
```

## Lưu ý

- State là digest lần deploy gần nhất. Nếu cache bị xoá, lần chạy sau chỉ ghi mốc
  (`baseline`), không deploy lại tất cả.
- Với service compose, script gọi `POST /api/v1/services/{uuid}/restart?latest=true`
  (tương đương nút "Pull Latest Images & Restart"); nếu server cũ trả 404/405 thì
  fallback sang `POST /api/v1/deploy?uuid=...`.
