#!/usr/bin/env bash
# Apply PiliPlus's Flutter SDK / material_ui patches.
#
# The patch files themselves are NOT vendored here: PiliPlus is GPL-3.0 while
# this repo is MIT, so the Dockerfile downloads them at build time from a pinned
# upstream commit (PILIPLUS_PATCH_REF) into /opt/piliplus-patches.
#
#   sdk      apply the 26 Flutter SDK patches (once, during the image build)
#   material apply the 9 material_ui patches to the pub cache (idempotent; run
#            before each Flutter build because the pub cache is a host volume)
set -euo pipefail

PATCH_ROOT="${PILIPLUS_PATCH_ROOT:-/opt/piliplus-patches}"
FLUTTER_ROOT="${FLUTTER_ROOT:-/opt/flutter}"

sdk_patches=(
  modal_barrier.patch
  text_selection.patch
  mouse_cursor.patch
  image_anim.patch
  layout_builder.patch
  navigation_drawer.patch
  popup_menu.patch
  fab.patch
  null_safety_for_selectable_region.patch
  selectable_region.patch
  editable_text.patch
  text_field.patch
  scroll_position.patch
  scrollable.patch
  scrollable_gesture.patch
  draggable_scrollable_sheet.patch
  scaffold.patch
  text.patch
  text_painter.patch
  sliver.patch
  refresh_indicator.patch
  double_tap_gesture.patch
  media_query.patch
  bottom_sheet_android.patch
  scroll_view.patch
  navigator.patch
)

material_patches=(
  modal_barrier_material.patch
  navigation_drawer.patch
  popup_menu.patch
  fab.patch
  text_field.patch
  scaffold.patch
  refresh_indicator.patch
  tabs.patch
  bottom_sheet_android.patch
)

case "${1:-}" in
  sdk)
    for p in "${sdk_patches[@]}"; do
      git -C "$FLUTTER_ROOT" apply "$PATCH_ROOT/sdk/$p"
      echo "applied sdk patch: $p"
    done
    ;;
  material)
    pub_hosted="${PUB_CACHE:-$HOME/.pub-cache}/hosted/pub.dev"
    target="$(find "$pub_hosted" -maxdepth 1 -type d -name 'material_ui-*' 2>/dev/null | sort -V | tail -n1)"
    [ -n "$target" ] || {
      echo "material_ui not found in $pub_hosted; run 'flutter pub get' first" >&2
      exit 1
    }
    echo "material_ui: $target"
    for p in "${material_patches[@]}"; do
      patch="$PATCH_ROOT/material/$p"
      if (cd "$target" && git apply --check "$patch" >/dev/null 2>&1); then
        (cd "$target" && git apply --whitespace=nowarn "$patch")
        echo "applied material patch: $p"
      elif (cd "$target" && git apply --reverse --check "$patch" >/dev/null 2>&1); then
        echo "already applied: $p"
      else
        echo "cannot apply $p (material_ui version mismatch?)" >&2
        exit 1
      fi
    done
    ;;
  *)
    echo "usage: $0 sdk|material" >&2
    exit 2
    ;;
esac
