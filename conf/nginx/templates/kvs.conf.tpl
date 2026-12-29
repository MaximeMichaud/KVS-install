# The KVS embed player (/embed/<id>/, rewritten to /player/iframe_embed.php by
# the KVS rewrites) exists to be framed by other sites, so it must not carry
# the frame restriction the rest of the site sends. Nginx drops a header whose
# value is empty.
map $uri $kvs_frame_options {
    default                      "SAMEORIGIN";
    ~^/player/iframe_embed\.php$ "";
}

# Paths no visitor may request: 1 refuses, the first match wins. The server
# below checks them before the KVS rewrites and before nginx picks a location,
# so no "location ^~" or nested handler of the site's own rules serves them.
# A server rewrite can select a location without re-running the server
# checks. Recheck the current URI in the selected file and PHP handlers.
# "volatile" keeps the first decision from being reused after a rewrite.
map $uri $kvs_private_path {
    volatile;
    default 0;
    # Keep phpMyAdmin closed in both phases, including its nested handlers.
    ~*^/phpmyadmin(?:/|$) 1;
    # Server-side files only.
    ~*^/(?:admin/(?:data|logs|smarty|stamp|template|tools)|blocks|langs|template|tmp|_INSTALL)(?:/|$) 1;
    # The admin panel calls two upload scripts of admin/include.
    ~^/admin/include/(?:uploader|get_upload_status)\.php$ 0;
    ~*^/admin/include(?:/|$) 1;
    # The page of a plugin loads its assets from admin/plugins, nothing else.
    ~*^/admin/plugins/.+\.(?:css(?:\.map)?|js(?:\.map)?|jpe?g|png|gif|ico|cur|heic|webp|tiff?|mp3|m4a|aac|ogg|midi?|wav|mp4|mov|webm|mpe?g|avi|ogv|flv|wmv|svgz?|ttf|ttc|otf|eot|woff2?)$ 0;
    ~*^/admin/plugins(?:/|$) 1;
    # Media and theme files: no directory, hidden file or script.
    ~*^/(?:contents2?|static)(?:/(?:.*/)?)?$ 1;
    ~*^/(?:contents2?|static)/(?:.*/)?\. 1;
    "~*^/(?:contents2?|static)/.*\.(?:(?:php[0-9]*|phps|pht|phtml|phar)(?:[./;]|$)|(?:cgi|pl|py|sh|aspx?|jsp)$)" 1;
}

# Unknown hosts must not reveal the site's content or canonical redirect.
map $host $kvs_known_host {
    default 0;
${PUBLIC_HOST_RULES}
}

server {
    listen 80 default_server;
    server_name _;
    return 444;
}

# Reject unknown/missing SNI before exposing a certificate with the site name.
server {
    listen 443 ssl default_server;
    ssl_reject_handshake on;
    server_name _;
    return 444;
}

# Main KVS site
server {
    listen                  443 ssl;
    http2                   on;
    server_name             ${MAIN_SERVER_NAME};
    # SNI may select this server even when HTTP Host is unknown or absent.
    if ($kvs_known_host = 0) { return 444; }
    if ($http_host = "") { return 444; }
    set                     $base ${KVS_ROOT};
    root                    $base;

    # Private paths, see the map above. Keep this before every rewrite.
    if ($kvs_private_path) { return 403; }

    # Optional client IP policy for the panel, before site rewrites.
    include /run/kvs-nginx/admin/*.conf;

    # SSL
    ssl_certificate         /etc/nginx/ssl/${DOMAIN}/cert.pem;
    ssl_certificate_key     /etc/nginx/ssl/${DOMAIN}/key.pem;

    # Security headers
    add_header X-Frame-Options $kvs_frame_options always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header X-XSS-Protection "1; mode=block" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains; preload" always;
    add_header Permissions-Policy "accelerometer=(), camera=(), geolocation=(), gyroscope=(), magnetometer=(), microphone=(), payment=*, usb=()";

    # index.php
    index                   index.php;

    # Fallback to index.php
    location / {
        if ($kvs_private_path) { return 403; }
        include /run/kvs-nginx/admin/*.conf;
        try_files $uri $uri/ /index.php?$query_string;
    }

    # Logging
    access_log /var/log/nginx/${DOMAIN}.access.log;
    error_log /var/log/nginx/${DOMAIN}.error.log warn;

    # Deny hidden paths before asset regular expressions can serve them.
    location ~ /\. {
        deny all;
    }

    # The KVS rewrites file marks these directories internal with plain prefix
    # locations, which lose to the asset and PHP handler regular expressions
    # below, so an asset extension under them would be served; deny them with a
    # regular expression evaluated first. These hold server-side files only:
    # the admin panel serves its own assets from admin/styles and admin/js, and
    # the signup captcha from the /captcha/ endpoint, never from these.
    # _INSTALL holds the installation files of the archive (install_db.sql,
    # the rewrites, install_permissions.sh): they stay there after a failed
    # database import, and an init run can extract them again while nginx
    # serves the site. A regular expression, unlike a prefix location, cannot
    # clash with a /_INSTALL/ location the site's own rewrites may hold.
    location ~ ^/(admin/(data|logs|smarty|stamp|template|tools)|tmp|_INSTALL)/ {
        deny all;
    }

    # KVS internal locations
    # Stock KVS marks these prefixes internal. A rewritten URI is
    # already internal, so refuse all file types before those prefixes.
    location ~* ^/(?:blocks|langs|template)(?:/|$) { deny all; }

    location ~* /blocks/.*\.php$ { internal; }
    location ~* /langs/.*\.php$ { internal; }
    location ~* /template/.*\.php$ { internal; }
    location ~* /tmp/.*\.php$ { internal; }
    # Uploads land under contents/, where no PHP runs under any name: a .phar,
    # or up.phar/x.php, which PHP-FPM would run as up.phar.
    location ~* ^/contents/.*\.(?:php|phar)(?:/|$) { deny all; }

    # The admin panel calls two upload scripts. Plugin assets use the
    # public asset handlers below, including any imported cache policy.
    location ~ ^/admin/include/(?!(uploader|get_upload_status)\.php$) {
        deny all;
    }
    location ~ ^/admin/plugins/(?!.*\.(?i:css(?:\.map)?|js(?:\.map)?|jpe?g|png|gif|ico|cur|heic|webp|tiff?|mp3|m4a|aac|ogg|midi?|wav|mp4|mov|webm|mpe?g|avi|ogv|flv|wmv|svgz?|ttf|ttc|otf|eot|woff2?)$) {
        deny all;
    }

    # KVS URL rewrites (from KVS archive _INSTALL/nginx_config.txt)
    include /etc/nginx/includes/kvs-rewrites.conf;

    # Assets, media
    location ~* \.(?:css(\.map)?|js(\.map)?|jpe?g|png|gif|ico|cur|heic|webp|tiff?|mp3|m4a|aac|ogg|midi?|wav|mp4|mov|webm|mpe?g|avi|ogv|flv|wmv)$ {
        if ($kvs_private_path) { return 403; }
        include /run/kvs-nginx/admin/*.conf;
        expires 180d;
        access_log off;
    }

    # SVG, fonts. A location with its own add_header inherits none of the
    # server's, so this one repeats the security headers above.
    location ~* \.(?:svgz?|ttf|ttc|otf|eot|woff2?)$ {
        if ($kvs_private_path) { return 403; }
        include /run/kvs-nginx/admin/*.conf;
        add_header X-Frame-Options $kvs_frame_options always;
        add_header X-Content-Type-Options "nosniff" always;
        add_header X-XSS-Protection "1; mode=block" always;
        add_header Referrer-Policy "strict-origin-when-cross-origin" always;
        add_header Strict-Transport-Security "max-age=31536000; includeSubDomains; preload" always;
        add_header Permissions-Policy "accelerometer=(), camera=(), geolocation=(), gyroscope=(), magnetometer=(), microphone=(), payment=*, usb=()";
        add_header Access-Control-Allow-Origin "*";
        expires 180d;
        access_log off;
    }

    # Protect videos from direct access
    location ^~ /contents/videos/ {
        if ($kvs_private_path) { return 403; }
        internal;
        aio threads=default;
        mp4;
        mp4_buffer_size     1M;
        mp4_max_buffer_size 3M;
    }

    # phpMyAdmin, refused at the top of this server by default
    location /phpmyadmin/ {
        if ($kvs_private_path) { return 403; }
        alias /usr/share/phpmyadmin/;
        index index.php;

        # Nested handlers take precedence over server-level expressions.
        location ~ /\. {
            deny all;
        }

        # Static files
        location ~* ^/phpmyadmin/(.+\.(css|js|ico|gif|png|jpg|jpeg|svg|woff|woff2|ttf|eot))$ {
            if ($kvs_private_path) { return 403; }
            alias /usr/share/phpmyadmin/$1;
            expires 180d;
            access_log off;
        }

        # PHP files
        location ~ ^/phpmyadmin/(.+\.php)$ {
            if ($kvs_private_path) { return 403; }
            alias /usr/share/phpmyadmin/$1;
            # phpMyAdmin's own PHP-FPM pool, apart from the site's PHP, on
            # the socket in the phpmyadmin-data volume that only nginx's
            # workers may open (php/docker-entrypoint.sh).
            fastcgi_pass unix:/usr/share/phpmyadmin/.kvs-fpm/php-fpm.sock;
            fastcgi_param SCRIPT_FILENAME $request_filename;
            include fastcgi_params;
            fastcgi_param HTTP_HOST $host;
            fastcgi_param SERVER_PORT ${PROJECT_HTTPS_PORT};
        }
    }

    # Handle PHP after all protected regular expression locations
    location ~ \.php$ {
        if ($kvs_private_path) { return 403; }
        include /run/kvs-nginx/admin/*.conf;
        ${RESOLVER_LINE}
        # Only a script that exists: PHP-FPM runs nothing in its place.
        try_files $fastcgi_script_name =404;
        # Through a variable, so that the resolver above looks the name up
        # again: a recreated PHP-FPM container can get another address, and
        # a name written here is resolved only when nginx starts.
        set $kvs_php_fpm ${PHP_FPM_UPSTREAM};
        fastcgi_pass $kvs_php_fpm;
        fastcgi_param SCRIPT_FILENAME $realpath_root$fastcgi_script_name;
        include fastcgi_params;
        fastcgi_param HTTP_HOST $host;
        fastcgi_param SERVER_PORT ${PROJECT_HTTPS_PORT};
        fastcgi_hide_header X-Powered-By;

        # Timeouts
        fastcgi_connect_timeout 60;
        fastcgi_send_timeout 300;
        fastcgi_read_timeout 300;
        fastcgi_buffer_size 64k;
        fastcgi_buffers 4 64k;
    }
}

# WWW redirect
${WWW_REDIRECT_BLOCK}

# HTTP redirect + ACME challenge
server {
    listen      80;
    server_name ${PUBLIC_SERVER_NAMES};
    if ($kvs_known_host = 0) { return 444; }
    if ($http_host = "") { return 444; }

    # ACME challenge
    location ^~ /.well-known/acme-challenge/ {
        root /var/www/_letsencrypt;
    }

    location / {
        return 301 https://${REDIRECT_HOST}${HTTPS_PORT_SUFFIX}$request_uri;
    }
}

# Internal-only endpoint used by the KVS Manticore integration. Port 8080 is
# not published by Compose, which avoids redirecting container-local API calls
# through the public TLS virtual host.
server {
    listen      8080;
    server_name manticore-api;
    root        /var/www/manticore-api;
    access_log  off;

    location ~ ^/kvs_manticore_search_(videos|albums|searches)\.php$ {
        ${RESOLVER_LINE}
        set $kvs_php_fpm ${PHP_FPM_UPSTREAM};
        fastcgi_pass $kvs_php_fpm;
        include fastcgi_params;
        fastcgi_param SCRIPT_FILENAME $document_root$fastcgi_script_name;
        fastcgi_hide_header X-Powered-By;
    }

    location / {
        return 404;
    }
}
