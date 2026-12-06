
    # ---- HTTPS 站点（提供 FB_TLS_CERT / FB_TLS_KEY 时启用） ----
    server {
        listen      __TLSPORT__ ssl;
        server_name _;

        ssl_certificate     __CERT__;
        ssl_certificate_key __KEY__;
        ssl_protocols       TLSv1.2 TLSv1.3;
        ssl_session_cache   shared:SSL:1m;
        ssl_session_timeout 10m;

        location ~ (^|/)\. { deny all; }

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
            add_header     Content-Security-Policy $fb_active_csp always;
            add_header     Content-Disposition $fb_attachment always;
        }

        location /__xaccel__/ {
            internal;
            alias        "__ROOT__/";
            add_header   Content-Security-Policy $fb_active_csp always;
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
