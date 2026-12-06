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

    access_log    off;
    sendfile      on;
    tcp_nopush    on;
    tcp_nodelay   on;
    keepalive_timeout  65;

    # 编译期 prefix 为 /none，运行时显式指定可写临时目录
    client_body_temp_path  __CACHE__/tmp/client_body;
    proxy_temp_path        __CACHE__/tmp/proxy;
    fastcgi_temp_path      __CACHE__/tmp/fastcgi;

    # 上传不限制大小（由应用层限制）
    client_max_body_size 0;
    client_body_buffer_size 128k;

    server {
        listen      __PORT__;
        server_name _;

        # ---- 静态文件直连：/<目录>/<文件> 由 nginx sendfile 直接发送，不经过 Python ----
        # 隐藏文件/目录（.git / .codebuddy / 认证数据等）全局拒绝
        location ~ (^|/)\. { deny all; }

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

        # 静态直链：先找真实文件，命中则直接发送；未命中（API/兜底）转 Flask
        location / {
            root           "__ROOT__";
            try_files      $uri @flask;
            autoindex      off;
            add_header     Content-Security-Policy $fb_active_csp always;
            add_header     Content-Disposition $fb_attachment always;
        }

        # 旧接口兼容：X-Accel-Redirect 内部发送（/api/file 仍可用）
        location /__xaccel__/ {
            internal;
            alias        "__ROOT__/";
            add_header   Content-Security-Policy $fb_active_csp always;
            location ~ (^|/)\. { deny all; }
        }

        # 管理页面与所有 API → Flask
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
