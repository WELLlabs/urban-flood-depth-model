# Rendered by scripts/common.sh (switch_router) to router/conf.d/default.conf.
# __APP_PORT__ = flood's fixed port (host nginx -> here), __ACTIVE_PORT__ = active color's port.
server {
    listen 127.0.0.1:__APP_PORT__;
    server_name _;
    server_tokens off;

    # Image and video uploads (/predict, /predict_video).
    client_max_body_size 2g;

    location / {
        proxy_pass http://127.0.0.1:__ACTIVE_PORT__;
        proxy_http_version 1.1;
        proxy_set_header Host $host;
        proxy_set_header X-Real-IP $http_x_real_ip;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto $http_x_forwarded_proto;
        proxy_request_buffering off;
        proxy_read_timeout 3600s;
        proxy_send_timeout 3600s;
    }
}
