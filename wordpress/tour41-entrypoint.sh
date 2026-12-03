#!/bin/sh
set -eu

# tour41.net entrypoint wrapper
#
# Problem:
#   This stack mounts a persistent volume at /var/www/html so Nginx and php-fpm
#   share the same WordPress files. The upstream WordPress image only copies
#   /usr/src/wordpress -> /var/www/html if /var/www/html is empty.
#   After the first run, updates baked into the image (core/plugins/themes)
#   are masked by the existing volume contents.
#
# Goal:
#   - Keep /var/www/html persistent so WordPress can install additional plugins
#     and themes itself.
#   - Ensure image-baked core/plugins/themes are refreshed when the image is
#     updated.
#   - Preserve user-installed additions in wp-content.

SRC_ROOT="/usr/src/wordpress"
DST_ROOT="/var/www/html"

SRC_MARKER="$SRC_ROOT/.tour41-baked-revision"
DST_MARKER="$DST_ROOT/.tour41-baked-revision"

DST_BAKED_PLUGINS_LIST="$DST_ROOT/wp-content/.tour41-baked-plugins.txt"
DST_BAKED_THEMES_LIST="$DST_ROOT/wp-content/.tour41-baked-themes.txt"

log() {
  printf '%s\n' "tour41-entrypoint: $*" >&2
}

copy_if_missing() {
  # Copy source to destination only if destination does not already exist.
  # Usage: copy_if_missing /src/path /dst/path
  src="$1"
  dst="$2"

  if [ -e "$dst" ] || [ -L "$dst" ]; then
    log "Keeping existing override: $dst"
    return 0
  fi

  mkdir -p "$(dirname "$dst")"
  cp -a "$src" "$dst"
}

copy_replace() {
  # Replace a destination path with the source path (handles deletions).
  # Usage: copy_replace /src/path /dst/path
  src="$1"
  dst="$2"

  if [ -e "$dst" ] || [ -L "$dst" ]; then
    rm -rf "$dst"
  fi

  # Ensure parent exists
  mkdir -p "$(dirname "$dst")"
  cp -a "$src" "$dst"
}

sync_core_excluding_wp_content() {
  # Replace WordPress core in /var/www/html with the image's core.
  #
  # This makes WordPress core update along with the image even when the root
  # directory is backed by a persistent volume.
  #
  # Never downgrades: WordPress updates itself in place (minor auto-updates), so
  # the volume may already hold a newer core than an older image. Overwriting it
  # would silently roll the site back.
  # Only wp-admin/ and wp-includes/ are replaced wholesale (core-owned); other
  # top-level files are overwritten but never deleted, so site-local files such
  # as llms.txt or search-engine verification files survive.
  src_ver="$(core_version "$SRC_ROOT")"
  dst_ver="$(core_version "$DST_ROOT")"
  if [ -n "$src_ver" ] && [ -n "$dst_ver" ] && \
     php -r 'exit(version_compare($argv[1], $argv[2], "<") ? 0 : 1);' "$src_ver" "$dst_ver"; then
    log "Keeping installed WordPress $dst_ver (image ships older $src_ver)"
    return 0
  fi

  log "Refreshing WordPress core ${dst_ver:-none} -> $src_ver into $DST_ROOT (preserving wp-content and site files)"

  mkdir -p "$DST_ROOT"
  rm -rf "$DST_ROOT/wp-admin" "$DST_ROOT/wp-includes"

  # Copy everything except wp-content (and site-owned config) from the image.
  (
    cd "$SRC_ROOT"
    tar -cf - --exclude=./wp-content --exclude=./.htaccess --exclude=./wp-config.php .
  ) | (
    cd "$DST_ROOT"
    tar -xpf -
  )
}

core_version() {
  # Prints the WordPress version of the install rooted at $1 (empty if none).
  sed -n "s/^\$wp_version = '\([^']*\)';.*/\1/p" "$1/wp-includes/version.php" 2>/dev/null || true
}

sync_baked_plugins_and_themes() {
  log "Refreshing baked-in plugins and themes"

  tmp_plugins="$(mktemp)"
  tmp_themes="$(mktemp)"

  # Plugins
  if [ -d "$SRC_ROOT/wp-content/plugins" ]; then
    mkdir -p "$DST_ROOT/wp-content/plugins"
    for item in "$SRC_ROOT"/wp-content/plugins/*; do
      [ -e "$item" ] || continue
      name="$(basename "$item")"
      printf '%s\n' "$name" >> "$tmp_plugins"
      copy_if_missing "$item" "$DST_ROOT/wp-content/plugins/$name"
    done
  fi

  # Themes
  if [ -d "$SRC_ROOT/wp-content/themes" ]; then
    mkdir -p "$DST_ROOT/wp-content/themes"
    for item in "$SRC_ROOT"/wp-content/themes/*; do
      [ -e "$item" ] || continue
      name="$(basename "$item")"
      printf '%s\n' "$name" >> "$tmp_themes"
      copy_if_missing "$item" "$DST_ROOT/wp-content/themes/$name"
    done
  fi

  # Persist baked lists into the volume for the next run.
  mkdir -p "$DST_ROOT/wp-content"
  sort -u "$tmp_plugins" > "$DST_BAKED_PLUGINS_LIST" 2>/dev/null || :
  sort -u "$tmp_themes" > "$DST_BAKED_THEMES_LIST" 2>/dev/null || :
  rm -f "$tmp_plugins" "$tmp_themes" || true
}

maybe_sync_on_image_update() {
  # If we can't read the marker for some reason, fall back to always syncing.
  src_rev=""
  dst_rev=""

  if [ -f "$SRC_MARKER" ]; then
    src_rev="$(cat "$SRC_MARKER" 2>/dev/null || true)"
  fi
  if [ -f "$DST_MARKER" ]; then
    dst_rev="$(cat "$DST_MARKER" 2>/dev/null || true)"
  fi

  if [ -z "$src_rev" ]; then
    log "WARN: missing source revision marker; forcing sync"
  fi

  if [ "$src_rev" != "$dst_rev" ]; then
    log "Detected image update (src=$src_rev dst=$dst_rev); syncing"
    sync_core_excluding_wp_content
    sync_baked_plugins_and_themes

    # Persist the marker into the volume.
    if [ -f "$SRC_MARKER" ]; then
      cp -f "$SRC_MARKER" "$DST_MARKER" || true
    fi

    # Ensure php-fpm can read the files.
    if command -v chown >/dev/null 2>&1; then
      chown -R www-data:www-data "$DST_ROOT" || true
    fi
  else
    log "Image revision unchanged; skipping sync"
  fi
}

maybe_sync_on_image_update

# Hand off to the official WordPress entrypoint (config generation, etc.).
#
# Some runtimes/compose configurations can end up invoking the ENTRYPOINT
# without passing the image CMD, which would cause the upstream entrypoint to
# exit cleanly (code 0) and the container to restart-loop. Make the default
# explicit.
if [ "$#" -eq 0 ]; then
  set -- php-fpm
fi

exec /usr/local/bin/docker-entrypoint.sh "$@"
