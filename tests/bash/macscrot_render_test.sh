#!/bin/bash

#################################################################################
# Tests for macscrot_render, the offline ImageMagick marks renderer.            #
#                                                                               #
# These use real ImageMagick 7 (MAGICK_BIN, else `magick` on PATH) and jq, and  #
# skip with a reason when magick 7 is missing. The golden spec shared with the  #
# Lua marks model is rendered onto a synthetic 2880x1740 144-dpi capture.       #
#################################################################################

SCRIPT="${PWD}/home/bin/executable_macscrot_render"
GOLDEN_SPEC="${PWD}/tests/fixtures/screenshot_marks_golden_spec.json"
ICC_CANDIDATES=(
  "/System/Library/ColorSync/Profiles/Display P3.icc"
  /usr/share/color/icc/sRGB.icc
  /usr/share/color/icc/colord/sRGB.icc
)
ALT_FONT_CANDIDATES=(
  /usr/share/fonts/truetype/dejavu/DejaVuSerif.ttf
  /System/Library/Fonts/Supplemental/Georgia.ttf
  "/System/Library/Fonts/Supplemental/Courier New.ttf"
)

function set_up_before_script() {
  SHARED_TMP="$(mktemp -d)"
  TEST_JQ="${JQ_BIN:-$(command -v jq || true)}"
  TEST_MAGICK="${MAGICK_BIN:-$(command -v magick || true)}"
  if [[ -z "${TEST_MAGICK}" || ! -x "${TEST_MAGICK}" ]] ||
    ! "${TEST_MAGICK}" -version 2>/dev/null | grep -q '^Version: ImageMagick 7'; then
    TEST_MAGICK=""
  fi
  if [[ -z "${TEST_JQ}" || ! -x "${TEST_JQ}" ]]; then
    TEST_MAGICK=""
  fi
  export SHARED_TMP TEST_JQ TEST_MAGICK
  [[ -n "${TEST_MAGICK}" ]] || return 0

  TEST_ICC=""
  local candidate profile_args=()
  for candidate in "${ICC_CANDIDATES[@]}"; do
    if [[ -f "${candidate}" ]]; then
      TEST_ICC="${candidate}"
      break
    fi
  done
  export TEST_ICC
  if [[ -n "${TEST_ICC}" ]]; then
    profile_args=(-profile "${TEST_ICC}")
  fi

  # A gradient under a faint checkerboard: no two neighbouring regions share
  # pixels, so a missed redaction or a stray pixel cannot hide. ImageMagick
  # 7.1.2 drops an sRGB profile on write without png:preserve-iCCP.
  INPUT_PNG="${SHARED_TMP}/capture.png"
  "${TEST_MAGICK}" -size 1740x2880 gradient:'#1f3b73-#f2c14e' -rotate -90 \
    \( -size 2880x1740 pattern:checkerboard -alpha set -channel A \
    -evaluate set 20% +channel \) -compose over -composite \
    ${profile_args[@]+"${profile_args[@]}"} -define png:preserve-iCCP=true \
    -alpha set -define png:color-type=6 \
    -units PixelsPerInch -density 144 -depth 8 "png:${INPUT_PNG}"
  # Half size: the golden spec at scale 0.5, for the faster cases.
  SMALL_PNG="${SHARED_TMP}/small.png"
  "${TEST_MAGICK}" "${INPUT_PNG}" -resize 720x435! "png:${SMALL_PNG}"
  export INPUT_PNG SMALL_PNG

  GOLDEN_PNG="${SHARED_TMP}/golden.png"
  GOLDEN_RC=0
  MAGICK_BIN="${TEST_MAGICK}" JQ_BIN="${TEST_JQ}" "${SCRIPT}" \
    "${INPUT_PNG}" "${GOLDEN_SPEC}" "${GOLDEN_PNG}" \
    2>"${SHARED_TMP}/golden.err" || GOLDEN_RC=$?
  export GOLDEN_PNG GOLDEN_RC
}

function tear_down_after_script() {
  rm -rf "${SHARED_TMP}"
}

function set_up() {
  TEST_TMP="$(mktemp -d)"
  OUT="${TEST_TMP}/out.png"
  RUN_RC=0
}

function tear_down() {
  rm -rf "${TEST_TMP}"
}

function require_magick() {
  if [[ -z "${TEST_MAGICK:-}" ]]; then
    bashunit::skip "ImageMagick 7 (magick) and jq are required; set MAGICK_BIN or put magick on PATH"
    return 1
  fi
}

# render IN SPEC OUT, with real tools unless the caller exported overrides.
function render() {
  RUN_RC=0
  (
    cd "${TEST_TMP}" &&
      MAGICK_BIN="${RENDER_MAGICK:-${TEST_MAGICK}}" JQ_BIN="${TEST_JQ}" \
        "${SCRIPT}" "$@"
  ) >"${TEST_TMP}/stdout" 2>"${TEST_TMP}/stderr" || RUN_RC=$?
}

# Write the golden spec with a jq edit applied.
function spec_with() {
  local path="${TEST_TMP}/spec.json"
  "${TEST_JQ}" "$1" "${GOLDEN_SPEC}" >"${path}"
  printf '%s' "${path}"
}

function assert_rejected() {
  local fragment="$1"
  assert_not_equals "0" "${RUN_RC}"
  assert_file_not_exists "${OUT}"
  assert_file_not_exists "${TEST_TMP}/out.tmp.png"
  assert_equals "1" "$(wc -l <"${TEST_TMP}/stderr" | tr -d ' ')"
  assert_contains "${fragment}" "$(cat "${TEST_TMP}/stderr")"
  assert_empty "$(cat "${TEST_TMP}/stdout")"
}

function facts() {
  "${TEST_MAGICK}" identify -format '%m %w %h %x %y %[channels]' "$1"
}

# Differing-pixel count between two images ("AE" metric, no fuzz).
function differing_pixels() {
  "${TEST_MAGICK}" compare -metric AE "$1" "$2" null: 2>&1 | awk '{ print $1 }'
}

# Mean position (continuous pixel coordinates) of exact #FF3B30 pixels along a
# one-pixel crop. AXIS is x for a row crop and y for a column crop.
function red_centre() {
  local image="$1" geometry="$2" offset="$3" axis="$4"
  "${TEST_MAGICK}" "${image}" -crop "${geometry}" +repage txt:- |
    awk -F'[,:]' -v off="${offset}" -v axis="${axis}" '
      NR > 1 && /#FF3B30/ { sum += (axis == "y" ? $2 : $1) + off + 0.5; n++ }
      END { if (n) printf "%.2f", sum / n; else print "none" }'
}

function assert_near() {
  local expected="$1" actual="$2" tolerance="$3"
  if awk -v e="${expected}" -v a="${actual}" -v t="${tolerance}" \
    'BEGIN { d = e - a; if (d < 0) d = -d; exit !(a != "none" && d <= t) }'; then
    assert_true true
  else
    assert_equals "${expected} (within ${tolerance})" "${actual}"
  fi
}

# Height in pixels of the bright glyph ink in a rendered image.
function glyph_height() {
  "${TEST_MAGICK}" "$1" -alpha off -colorspace Gray -threshold 50% -trim -format '%h' info:
}

function text_spec() {
  local path="$1" size="$2"
  cat >"${path}" <<EOF
{"schema":1,"region":{"w":200,"h":100},"counts":{"marks":0,"redactions":0},"primitives":[{"op":"text","cx":100,"cy":50,"text":"8","size":${size},"weight":"regular","color":"#FFFFFF","alpha":1}]}
EOF
}

function test_golden_render_succeeds_quietly() {
  require_magick || return 0
  assert_equals "0" "${GOLDEN_RC}"
  assert_empty "$(cat "${SHARED_TMP}/golden.err")"
  assert_file_exists "${GOLDEN_PNG}"
  assert_file_not_exists "${SHARED_TMP}/golden.tmp.png"
}

function test_golden_render_keeps_format_size_density_and_profile() {
  require_magick || return 0
  assert_equals "PNG 2880 1740" "$(facts "${GOLDEN_PNG}" | cut -d' ' -f1-3)"
  assert_equals "$(facts "${INPUT_PNG}")" "$(facts "${GOLDEN_PNG}")"
  if [[ -n "${TEST_ICC}" ]]; then
    "${TEST_MAGICK}" "${INPUT_PNG}" "icc:${TEST_TMP}/in.icc"
    "${TEST_MAGICK}" "${GOLDEN_PNG}" "icc:${TEST_TMP}/out.icc"
    assert_files_equals "${TEST_TMP}/in.icc" "${TEST_TMP}/out.icc"
  fi
}

function test_golden_render_changes_no_pixel_outside_the_primitives() {
  require_magick || return 0
  # Generous pixel bounds per primitive (strokes extend half their width;
  # text gets half an em per glyph), each grown by 2 px.
  local mask_args=()
  local line
  while IFS= read -r line; do
    mask_args+=(-draw "${line}")
  done < <("${TEST_JQ}" -r '
    .primitives[]
    | if .op == "rect_fill" then [.x, .y, .x + .w, .y + .h]
      elif .op == "rrect_stroke" then
        (.width / 2) as $h | [.x - $h, .y - $h, .x + .w + $h, .y + .h + $h]
      elif .op == "circle_stroke" then
        (.r + .width / 2) as $e | [.cx - $e, .cy - $e, .cx + $e, .cy + $e]
      elif .op == "circle_fill" then [.cx - .r, .cy - .r, .cx + .r, .cy + .r]
      else ((.text | length) * .size / 2) as $hw
        | [.cx - $hw, .cy - .size, .cx + $hw, .cy + .size]
      end
    | map(. * 2)
    | "rectangle \((.[0] | floor) - 2),\((.[1] | floor) - 2) \((.[2] | ceil) + 2),\((.[3] | ceil) + 2)"
  ' "${GOLDEN_SPEC}")
  assert_equals "36" "${#mask_args[@]}" # 18 primitives, two words each

  "${TEST_MAGICK}" "${INPUT_PNG}" +antialias -fill black -stroke none \
    "${mask_args[@]}" "png:${TEST_TMP}/in_masked.png"
  "${TEST_MAGICK}" "${GOLDEN_PNG}" +antialias -fill black -stroke none \
    "${mask_args[@]}" "png:${TEST_TMP}/out_masked.png"

  assert_not_equals "0" "$(differing_pixels "${INPUT_PNG}" "${GOLDEN_PNG}")"
  assert_equals "0" "$(differing_pixels "${TEST_TMP}/in_masked.png" "${TEST_TMP}/out_masked.png")"
}

function test_golden_render_centres_strokes_on_the_scaled_paths() {
  require_magick || return 0
  # Mid-image box: path (196,146)-(604,374) pt at scale 2.
  assert_near "292" "$(red_centre "${GOLDEN_PNG}" 1x40+800+272 272 y)" 1
  assert_near "392" "$(red_centre "${GOLDEN_PNG}" 40x1+372+520 372 x)" 1
  # Pin ring centred at (900,300) pt with radius 14 pt: top at y = 572 px.
  assert_near "572" "$(red_centre "${GOLDEN_PNG}" 1x40+1800+552 552 y)" 1
}

function test_golden_render_redactions_are_one_solid_colour() {
  require_magick || return 0
  local geometry colors
  # Top and bottom quarter bands of the labelled 600x80 px bar, then the
  # whole unlabelled 60x20 px bar.
  for geometry in 600x20+520+1000 600x20+520+1060 60x20+2000+1200; do
    colors="$("${TEST_MAGICK}" "${GOLDEN_PNG}" -crop "${geometry}" +repage -unique-colors txt:- | tail -n +2)"
    assert_equals "1" "$(printf '%s\n' "${colors}" | wc -l | tr -d ' ')"
    assert_contains "#1C1C1E" "${colors}"
  done
  # The labelled bar carries its grey label between the bands.
  assert_contains "#8E8E93" \
    "$("${TEST_MAGICK}" "${GOLDEN_PNG}" -crop 600x40+520+1020 +repage -unique-colors txt:-)"
}

function test_golden_render_badges_hold_white_numerals() {
  require_magick || return 0
  local centre cx cy white
  for centre in "221.78 171.78" "188.22 138.22" "882.32 282.32"; do
    read -r cx cy <<<"${centre}"
    # A 28 px square inside the 22 px red disc never reaches the white rim.
    white="$("${TEST_MAGICK}" "${GOLDEN_PNG}" \
      -crop "28x28+$(awk -v v="${cx}" 'BEGIN { printf "%d", v * 2 - 14 }')+$(awk -v v="${cy}" 'BEGIN { printf "%d", v * 2 - 14 }')" \
      +repage -alpha off -fill black +opaque white -format '%[fx:round(mean * w * h)]' info:)"
    assert_greater_than "30" "${white}"
    assert_less_than "500" "${white}"
  done
}

function test_glyph_height_follows_the_scale_not_the_png_density() {
  require_magick || return 0
  text_spec "${TEST_TMP}/text.json" 40
  "${TEST_MAGICK}" -size 400x200 xc:black -units PixelsPerInch -density 144 "png:${TEST_TMP}/d144.png"
  "${TEST_MAGICK}" -size 400x200 xc:black -units PixelsPerInch -density 72 "png:${TEST_TMP}/d72.png"
  "${TEST_MAGICK}" -size 200x100 xc:black -units PixelsPerInch -density 72 "png:${TEST_TMP}/s1.png"

  local name heights=()
  for name in d144 d72 s1; do
    OUT="${TEST_TMP}/${name}_out.png"
    render "${TEST_TMP}/${name}.png" "${TEST_TMP}/text.json" "${OUT}"
    assert_equals "0" "${RUN_RC}"
    heights+=("$(glyph_height "${OUT}")")
  done

  # 144 dpi and 72 dpi agree; doubling the scale doubles the glyph; a digit
  # is roughly 0.6-0.85 em, and the em is size x scale = 80 px.
  assert_equals "${heights[1]}" "${heights[0]}"
  assert_near "$((heights[2] * 2))" "${heights[0]}" 3
  assert_greater_than "47" "${heights[0]}"
  assert_less_than "69" "${heights[0]}"
}

function test_macscrot_font_selects_the_font_file() {
  require_magick || return 0
  local font="" candidate
  for candidate in "${ALT_FONT_CANDIDATES[@]}"; do
    if [[ -f "${candidate}" ]]; then
      font="${candidate}"
      break
    fi
  done
  if [[ -z "${font}" ]]; then
    bashunit::skip "no alternate font file found for the MACSCROT_FONT case"
    return
  fi
  text_spec "${TEST_TMP}/text.json" 40
  "${TEST_MAGICK}" -size 400x200 xc:black "png:${TEST_TMP}/black.png"

  OUT="${TEST_TMP}/default.png"
  render "${TEST_TMP}/black.png" "${TEST_TMP}/text.json" "${OUT}"
  assert_equals "0" "${RUN_RC}"
  OUT="${TEST_TMP}/override.png"
  MACSCROT_FONT="${font}" render "${TEST_TMP}/black.png" "${TEST_TMP}/text.json" "${OUT}"
  assert_equals "0" "${RUN_RC}"

  assert_not_equals "0" "$(differing_pixels "${TEST_TMP}/default.png" "${TEST_TMP}/override.png")"
  assert_greater_than "0" "$(glyph_height "${TEST_TMP}/override.png")"
}

function test_mark_drawn_across_a_redaction_still_verifies() {
  require_magick || return 0
  # A pin ring and badge on top of the labelled redaction bar.
  local spec
  spec="$(spec_with '.primitives += [
    {"op":"circle_stroke","cx":300,"cy":520,"r":14,"width":6.6,"color":"#FFFFFF","alpha":0.92},
    {"op":"circle_stroke","cx":300,"cy":520,"r":14,"width":3.6,"color":"#FF3B30","alpha":1},
    {"op":"circle_fill","cx":282.32,"cy":502.32,"r":13,"color":"#FFFFFF","alpha":1},
    {"op":"text","cx":282.32,"cy":502.32,"text":"4","size":13,"weight":"bold","color":"#FFFFFF","alpha":1}
  ] | .counts.marks = 4')"
  render "${SMALL_PNG}" "${spec}" "${OUT}"
  assert_equals "0" "${RUN_RC}"
  assert_empty "$(cat "${TEST_TMP}/stderr")"
  assert_contains "#1C1C1E" \
    "$("${TEST_MAGICK}" "${OUT}" -crop 60x10+200+250 +repage -unique-colors txt:-)"
}

function test_zero_area_redaction_draws_nothing() {
  require_magick || return 0
  local spec
  spec="$(spec_with '.primitives = [{"op":"rect_fill","x":100,"y":500,"w":40,"h":0,"color":"#1C1C1E","alpha":1}]
    | .counts = {"marks":0,"redactions":1}')"
  render "${SMALL_PNG}" "${spec}" "${OUT}"
  assert_equals "0" "${RUN_RC}"
  assert_equals "0" "$(differing_pixels "${SMALL_PNG}" "${OUT}")"
}

function test_verification_rejects_a_redaction_that_did_not_paint_solid() {
  require_magick || return 0
  # A magick wrapper turns every opaque redaction fill translucent, as a
  # drawing bug would; the secret underneath must never ship.
  cat >"${TEST_TMP}/magick" <<EOF
#!/bin/bash
args=()
for arg in "\$@"; do
  args+=("\${arg//rgba(28,28,30,1)/rgba(28,28,30,0.5)}")
done
exec "${TEST_MAGICK}" "\${args[@]}"
EOF
  chmod +x "${TEST_TMP}/magick"
  RENDER_MAGICK="${TEST_TMP}/magick" render "${SMALL_PNG}" "${GOLDEN_SPEC}" "${OUT}"
  assert_rejected "redaction is not a solid fill"
}

function test_verification_rejects_a_render_that_changes_size() {
  require_magick || return 0
  # A magick wrapper shaves a column off the render, but not off identify.
  cat >"${TEST_TMP}/magick" <<EOF
#!/bin/bash
last="\${!#}"
if [[ "\$1" != identify && "\${last}" == *.tmp.png ]]; then
  set -- "\${@:1:\$((\$# - 1))}" -extent 719x435 "\${last}"
fi
exec "${TEST_MAGICK}" "\$@"
EOF
  chmod +x "${TEST_TMP}/magick"
  RENDER_MAGICK="${TEST_TMP}/magick" render "${SMALL_PNG}" "${GOLDEN_SPEC}" "${OUT}"
  assert_rejected "does not keep the input's format, size, and density"
}

function test_rejects_unknown_op() {
  require_magick || return 0
  render "${SMALL_PNG}" "$(spec_with '.primitives[0].op = "arrow"')" "${OUT}"
  assert_rejected "not a valid schema-1 marks spec"
}

function test_rejects_bad_colours() {
  require_magick || return 0
  render "${SMALL_PNG}" "$(spec_with '.primitives[3].color = "red"')" "${OUT}"
  assert_rejected "not a valid schema-1 marks spec"
  render "${SMALL_PNG}" "$(spec_with '.primitives[3].color = "#FF3B3"')" "${OUT}"
  assert_rejected "not a valid schema-1 marks spec"
}

function test_rejects_out_of_bounds_values() {
  require_magick || return 0
  render "${SMALL_PNG}" "$(spec_with '.primitives[3].x = 1442')" "${OUT}"
  assert_rejected "not a valid schema-1 marks spec"
  render "${SMALL_PNG}" "$(spec_with '.primitives[5].cy = -2')" "${OUT}"
  assert_rejected "not a valid schema-1 marks spec"
  render "${SMALL_PNG}" "$(spec_with '.primitives[3].width = 17')" "${OUT}"
  assert_rejected "not a valid schema-1 marks spec"
  render "${SMALL_PNG}" "$(spec_with '.primitives[3].r = 65')" "${OUT}"
  assert_rejected "not a valid schema-1 marks spec"
  render "${SMALL_PNG}" "$(spec_with '.primitives[1].size = 49')" "${OUT}"
  assert_rejected "not a valid schema-1 marks spec"
  render "${SMALL_PNG}" "$(spec_with '.counts.marks = 1.5')" "${OUT}"
  assert_rejected "not a valid schema-1 marks spec"
}

function test_rejects_wrong_schema() {
  require_magick || return 0
  render "${SMALL_PNG}" "$(spec_with '.schema = 2')" "${OUT}"
  assert_rejected "not a valid schema-1 marks spec"
}

function test_rejects_more_than_400_primitives() {
  require_magick || return 0
  render "${SMALL_PNG}" "$(spec_with '.primitives = [range(401)
    | {"op":"circle_fill","cx":10,"cy":10,"r":2,"color":"#FFFFFF","alpha":1}]')" "${OUT}"
  assert_rejected "not a valid schema-1 marks spec"
}

function test_rejects_text_outside_the_whitelist() {
  require_magick || return 0
  local text
  for text in '"; touch PWNED; "' '$(touch PWNED)' '1\n2' '100' '@/etc/passwd'; do
    render "${SMALL_PNG}" "$(spec_with ".primitives[1].text = \"${text//\"/\\\"}\"")" "${OUT}"
    assert_rejected "not a valid schema-1 marks spec"
  done
  assert_file_not_exists "${TEST_TMP}/PWNED"
}

function test_rejects_translucent_redaction_and_extra_keys() {
  require_magick || return 0
  render "${SMALL_PNG}" "$(spec_with '.primitives[0].alpha = 0.5')" "${OUT}"
  assert_rejected "not a valid schema-1 marks spec"
  render "${SMALL_PNG}" "$(spec_with '.primitives[3].dash = [2, 2]')" "${OUT}"
  assert_rejected "not a valid schema-1 marks spec"
}

function test_rejects_more_than_one_json_document() {
  require_magick || return 0
  cat "${GOLDEN_SPEC}" "${GOLDEN_SPEC}" >"${TEST_TMP}/double.json"
  render "${SMALL_PNG}" "${TEST_TMP}/double.json" "${OUT}"
  assert_rejected "not a valid schema-1 marks spec"
}

function test_rejects_aspect_mismatch_and_out_of_range_scale() {
  require_magick || return 0
  "${TEST_MAGICK}" -size 720x400 xc:gray "png:${TEST_TMP}/wide.png"
  render "${TEST_TMP}/wide.png" "${GOLDEN_SPEC}" "${OUT}"
  assert_rejected "does not match the 1440x870 pt spec region"

  # 648 px across 1440 pt is scale 0.45, under the 0.5 floor.
  "${TEST_MAGICK}" -size 648x392 xc:gray "png:${TEST_TMP}/tiny.png"
  render "${TEST_TMP}/tiny.png" "${GOLDEN_SPEC}" "${OUT}"
  assert_rejected "at one scale in [0.5, 4]"
}

function test_rejects_non_png_input() {
  require_magick || return 0
  "${TEST_MAGICK}" -size 720x435 xc:gray "jpeg:${TEST_TMP}/capture.png"
  render "${TEST_TMP}/capture.png" "${GOLDEN_SPEC}" "${OUT}"
  assert_rejected "is not a readable PNG"
}

function test_rejects_missing_magick() {
  require_magick || return 0
  RENDER_MAGICK="${TEST_TMP}/no-such-magick" render "${SMALL_PNG}" "${GOLDEN_SPEC}" "${OUT}"
  assert_rejected "ImageMagick not found"
}

function test_rejects_missing_font() {
  require_magick || return 0
  MACSCROT_FONT="${TEST_TMP}/no-such-font.ttf" render "${SMALL_PNG}" "${GOLDEN_SPEC}" "${OUT}"
  assert_rejected "no usable font file"
}

function test_failure_removes_a_stale_output() {
  require_magick || return 0
  printf 'stale\n' >"${OUT}"
  render "${SMALL_PNG}" "$(spec_with '.schema = 0')" "${OUT}"
  assert_rejected "not a valid schema-1 marks spec"
}

function test_refuses_to_overwrite_its_input() {
  require_magick || return 0
  cp "${SMALL_PNG}" "${TEST_TMP}/capture.png"
  OUT="${TEST_TMP}/capture.png"
  render "${TEST_TMP}/capture.png" "${GOLDEN_SPEC}" "${OUT}"
  assert_not_equals "0" "${RUN_RC}"
  assert_contains "would overwrite an input" "$(cat "${TEST_TMP}/stderr")"
  assert_files_equals "${SMALL_PNG}" "${TEST_TMP}/capture.png"
}

function test_usage_errors_exit_2() {
  render "${TEST_TMP}/in.png" "${GOLDEN_SPEC}"
  assert_equals "2" "${RUN_RC}"
  assert_contains "usage: macscrot_render IN.png SPEC.json OUT.png" "$(cat "${TEST_TMP}/stderr")"
  render "${TEST_TMP}/in.png" "${GOLDEN_SPEC}" "${TEST_TMP}/out.jpg"
  assert_equals "2" "${RUN_RC}"
}
