worker_processes  auto;
# daemon 模式：nginx 自行 fork 到后台并把 master PID 写入 nginx.pid，
# 便于看门狗精确检查与停止，避免包装子 shell 层导致 PID 失真。
daemon           on;
pid              __CACHE__/nginx.pid;
error_log        __CACHE__/nginx-error.log warn;

events {
    worker_connections  4096;
    multi_accept        on;
}

http {
    include       __NGINX_CONF__/mime.types;
    default_type  application/octet-stream;

    # M1：静态直链不经 Flask，按内容类型补 CSP 沙箱 / 附件下载头
    map $sent_http_content_type $fb_active_csp {
        default "";
        "~^(text/html|image/svg\+xml|application/xhtml\+xml|text/xml|application/xml|text/javascript|application/javascript)" "sandbox";
    }
    map $sent_http_content_type $fb_active_attach {
        default "";
        "~^(text/html|image/svg\+xml|application/xhtml\+xml|text/xml|application/xml|text/javascript|application/javascript)" "attachment";
    }
    # dl=1 强制下载；未带 dl 时用主动内容判断
    map $arg_dl $fb_attachment {
        default $fb_active_attach;
        "1" "attachment";
    }

    # 基础限速：登录接口单独一个 zone（防在线暴力破解），普通 API 一个 zone，
    # 另有单 IP 并发连接上限，防止一个来源把 worker 连接数吃满。
    # rate=5r/m 表示每分钟 5 次，配合 burst=3：应用层还有"连续 4 次失败锁 IP"兜底。
    limit_req_zone   $binary_remote_addr zone=fb_login:1m  rate=5r/m;
    limit_req_zone   $binary_remote_addr zone=fb_api:10m   rate=30r/s;
    limit_conn_zone  $binary_remote_addr zone=fb_conn:10m;
    limit_req_status  429;
    limit_conn_status 429;

    access_log    off;
    sendfile      on;
    tcp_nopush    on;
    tcp_nodelay   on;
    keepalive_timeout  65;

    # 编译期 prefix 为 /none，运行时显式指定可写临时目录
    client_body_temp_path  __CACHE__/tmp/client_body;
    proxy_temp_path        __CACHE__/tmp/proxy;
    fastcgi_temp_path      __CACHE__/tmp/fastcgi;

    # 与应用层 MAX_UPLOAD_MB 对齐：分片为 8MB，留足余量。
    # 原值 0（不限）意味着未认证请求即可把 client_body 临时目录写满。
    client_max_body_size 64m;
    server_tokens    off;
    client_body_buffer_size 128k;

    server {
        listen      __PORT__;
        server_name _;

__HTTP_REDIRECT__
        # 单 IP 并发连接上限：多文件并发上传时单个浏览器会开若干连接，
        # 100 足够，同时挡住单 IP 打满 worker_connections 的情况。
        limit_conn fb_conn 100;

        # ---- 静态文件直连：/<目录>/<文件> 由 nginx sendfile 直接发送，不经过 Python ----
        # 隐藏文件/目录（.git / .codebuddy / 认证数据等）全局拒绝
        location ~ (^|/)\. { deny all; }

        # 健康检查：直通 Flask（启动器与外部探活都打这里），不参与静态匹配
        location = /__ping {
            proxy_pass       http://127.0.0.1:__INNER__;
            proxy_http_version 1.1;
            proxy_set_header Host              $host;
            proxy_set_header X-Real-IP         $remote_addr;
            proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            access_log       off;
        }

        # 登录接口：单独限速（5 次/分钟，突发 3）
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

        # API 前缀明确转 Flask：否则用户在 ROOT 下创建 api/ 目录后，
        # 下面的静态 location 会优先命中，把真实接口全部遮蔽成文件/404。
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

        # 首页（服务端按会话分流登录页/应用页）→ Flask
        location = / {
            proxy_pass       http://127.0.0.1:__INNER__;
            proxy_http_version 1.1;
            proxy_set_header Host              $host;
            proxy_set_header X-Real-IP         $remote_addr;
            proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_buffering  off;
        }

        # 静态直链：先找真实文件，命中则直接发送；未命中（兜底）转 Flask
        location / {
            root           "__ROOT__";
            try_files      $uri @flask;
            autoindex      off;
            add_header     Content-Security-Policy $fb_active_csp always;
            add_header     Content-Disposition $fb_attachment always;
            add_header     X-Content-Type-Options nosniff always;
        }

        # 旧接口兼容：X-Accel-Redirect 内部发送（/api/file 仍可用）
        location /__xaccel__/ {
            internal;
            alias        "__ROOT__/";
            add_header   Content-Security-Policy $fb_active_csp always;
            add_header   X-Content-Type-Options nosniff always;
            location ~ (^|/)\. { deny all; }
        }

        # 兜底与旧接口 → Flask
        location @flask {
            proxy_pass       http://127.0.0.1:__INNER__;
            proxy_http_version 1.1;
            proxy_set_header Host              $host;
            proxy_set_header X-Real-IP         $remote_addr;
            proxy_set_header X-Forwarded-For   $proxy_add_x_forwarded_for;
            proxy_set_header X-Forwarded-Proto $scheme;
            proxy_buffering  off;
        }
    }
__SSL_BLOCK__
}
