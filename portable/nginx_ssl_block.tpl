
    # ---- HTTPS 站点（提供 FB_TLS_CERT / FB_TLS_KEY 时启用） ----
    server {
        listen      __TLSPORT__ ssl;
        server_name _;

        ssl_certificate     __CERT__;
        ssl_certificate_key __KEY__;
        ssl_protocols       TLSv1.2 TLSv1.3;
        ssl_session_cache   shared:SSL:1m;
        ssl_session_timeout 10m;

        # HSTS 只在 TLS 站点下发：http 站点下发会污染明文访问
        add_header Strict-Transport-Security "max-age=31536000" always;

        limit_conn fb_conn 100;

        location ~ (^|/)\. { deny all; }

        # 健康检查：直通 Flask
        location = /__ping {
            proxy_pass       http://127.0.0.1:__INNER__;
            proxy_http_version 1.1;
            proxy_set_header Host              $host;
            proxy_set_header X-Real-IP         $remote_addr;
            proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            access_log       off;
        }

        # 登录接口：独立限速（5 次/分钟，突发 3）
        location = /api/auth/login {
            limit_req        zone=fb_login burst=3 nodelay;
            proxy_pass       http://127.0.0.1:__INNER__;
            proxy_http_version 1.1;
            proxy_set_header Host              $host;
            proxy_set_header X-Real-IP         $remote_addr;
            proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_buffering  off;
        }

        # API 前缀明确转 Flask：避免 ROOT 下的 api/ 目录遮蔽真实接口
        location ^~ /api/ {
            limit_req        zone=fb_api burst=60 nodelay;
            proxy_pass       http://127.0.0.1:__INNER__;
            proxy_http_version 1.1;
            proxy_set_header Host              $host;
            proxy_set_header X-Real-IP         $remote_addr;
            proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_buffering  off;
        }

        location = / {
            proxy_pass       http://127.0.0.1:__INNER__;
            proxy_http_version 1.1;
            proxy_set_header Host              $host;
            proxy_set_header X-Real-IP         $remote_addr;
            proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_buffering  off;
        }

        location / {
            root           "__ROOT__";
            try_files      $uri @flask_tls;
            autoindex      off;
            # 该 location 自带 add_header，不再继承 server 级的 HSTS，需重复声明
            add_header     Strict-Transport-Security "max-age=31536000" always;
            add_header     Content-Security-Policy $fb_active_csp always;
            add_header     Content-Disposition $fb_attachment always;
            add_header     X-Content-Type-Options nosniff always;
        }

        location /__xaccel__/ {
            internal;
            alias        "__ROOT__/";
            add_header   Content-Security-Policy $fb_active_csp always;
            add_header   X-Content-Type-Options nosniff always;
            location ~ (^|/)\. { deny all; }
        }

        location @flask_tls {
            proxy_pass       http://127.0.0.1:__INNER__;
            proxy_http_version 1.1;
            proxy_set_header Host              $host;
            proxy_set_header X-Real-IP         $remote_addr;
            proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_buffering  off;
        }
    }
