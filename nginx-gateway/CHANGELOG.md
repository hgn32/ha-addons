## 0.10.10

- nginx を 1.30.7 から 1.30.9 に更新した（1.30.8・1.30.9 で直った脆弱性への対応。
  リクエストボディ破棄時の use-after-free CVE-2026-137663、TLS 1.3 keepalive のセグフォ
  CVE-2026-141128、`underscores_in_headers` のバッファオーバーフロー CVE-2026-141132、
  `$document_root` 経由のメモリ漏えい CVE-2026-141133、HTTP/3 + OCSP の use-after-free
  CVE-2026-141135、mp4 モジュールのバッファオーバーフロー CVE-2026-141138、
  `ssl_early_data` の過剰 CPU 使用 CVE-2026-132779 ほか）。
  この版から安定版 tarball の署名者が Sergey Kandaurov から Roman Arutyunyan に変わっている

## 0.10.9

- アクセスログのローテーションを追加した。`/share/nginx/logs/*.log` を毎日（`log_rotate_schedule`・既定 00:00 JST）
  `<名前>.log.<日時>.gz` に切り替えて圧縮し、`log_retention_days`（既定 14）日より古いものを消す。
  結果はログタブに `[log-rotate] ...` と出る

## 0.10.8

- nginx を 1.30.6 から 1.30.7 に更新した（1.30.7 で直った脆弱性への対応。
  HTTP/2 のフロー制御のメモリ破壊 CVE-2026-123007、TLS 1.3 のリクエストボディ読み込みの無限ループ
  CVE-2026-118899、stream の SNI とクライアント証明書の検証 CVE-2026-120967 ほか）
