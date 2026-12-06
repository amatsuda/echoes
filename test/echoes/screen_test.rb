# frozen_string_literal: true

require "test_helper"

class Echoes::ScreenTest < Test::Unit::TestCase
  setup do
    @screen = Echoes::Screen.new(rows: 5, cols: 10)
  end

  test "initial state" do
    assert_equal(5, @screen.rows)
    assert_equal(10, @screen.cols)
    assert_equal(0, @screen.cursor.row)
    assert_equal(0, @screen.cursor.col)
  end

  test "put_char writes and advances cursor" do
    @screen.put_char("A")
    assert_equal("A", @screen.grid[0][0].char)
    assert_equal(0, @screen.cursor.row)
    assert_equal(1, @screen.cursor.col)
  end

  test "put_char sets pending wrap at end of line" do
    10.times { |i| @screen.put_char(("A".ord + i).chr) }
    assert_equal(0, @screen.cursor.row)
    assert_equal(9, @screen.cursor.col)  # stays at last col
    assert_true(@screen.pending_wrap)

    # Next char triggers deferred wrap
    @screen.put_char("Z")
    assert_equal(1, @screen.cursor.row)
    assert_equal(1, @screen.cursor.col)
    assert_equal("Z", @screen.grid[1][0].char)
    assert_false(@screen.pending_wrap)
  end

  test "carriage_return" do
    @screen.put_char("A")
    @screen.put_char("B")
    @screen.carriage_return
    assert_equal(0, @screen.cursor.col)
    assert_equal(0, @screen.cursor.row)
  end

  test "line_feed" do
    @screen.line_feed
    assert_equal(1, @screen.cursor.row)
  end

  test "line_feed scrolls at bottom" do
    @screen.put_char("X")
    @screen.cursor.row = 4 # last row
    @screen.line_feed
    assert_equal(4, @screen.cursor.row)
    # First row should now be blank (scrolled away)
    assert_equal(" ", @screen.grid[0][0].char)
  end

  test "move_cursor" do
    @screen.move_cursor(2, 5)
    assert_equal(2, @screen.cursor.row)
    assert_equal(5, @screen.cursor.col)
  end

  test "move_cursor clamps to bounds" do
    @screen.move_cursor(100, 100)
    assert_equal(4, @screen.cursor.row)
    assert_equal(9, @screen.cursor.col)

    @screen.move_cursor(-1, -1)
    assert_equal(0, @screen.cursor.row)
    assert_equal(0, @screen.cursor.col)
  end

  test "move_cursor_up" do
    @screen.cursor.row = 3
    @screen.move_cursor_up(2)
    assert_equal(1, @screen.cursor.row)
  end

  test "move_cursor_up clamps at 0" do
    @screen.cursor.row = 1
    @screen.move_cursor_up(5)
    assert_equal(0, @screen.cursor.row)
  end

  test "move_cursor_down" do
    @screen.move_cursor_down(2)
    assert_equal(2, @screen.cursor.row)
  end

  test "move_cursor_up stops at scroll_top when inside scroll region" do
    @screen = Echoes::Screen.new(rows: 10, cols: 10)
    @screen.set_scroll_region(2, 7)
    @screen.cursor.row = 4
    @screen.move_cursor_up(10)
    assert_equal(2, @screen.cursor.row)
  end

  test "move_cursor_up ignores scroll_top when above scroll region" do
    @screen = Echoes::Screen.new(rows: 10, cols: 10)
    @screen.set_scroll_region(2, 7)
    @screen.cursor.row = 1
    @screen.move_cursor_up(10)
    assert_equal(0, @screen.cursor.row)
  end

  test "move_cursor_down stops at scroll_bottom when inside scroll region" do
    @screen = Echoes::Screen.new(rows: 10, cols: 10)
    @screen.set_scroll_region(2, 7)
    @screen.cursor.row = 4
    @screen.move_cursor_down(10)
    assert_equal(7, @screen.cursor.row)
  end

  test "move_cursor_down ignores scroll_bottom when below scroll region" do
    @screen = Echoes::Screen.new(rows: 10, cols: 10)
    @screen.set_scroll_region(2, 5)
    @screen.cursor.row = 7
    @screen.move_cursor_down(10)
    assert_equal(9, @screen.cursor.row)
  end

  test "move_cursor_forward" do
    @screen.move_cursor_forward(3)
    assert_equal(3, @screen.cursor.col)
  end

  test "move_cursor_backward" do
    @screen.cursor.col = 5
    @screen.move_cursor_backward(2)
    assert_equal(3, @screen.cursor.col)
  end

  test "tab" do
    @screen.cursor.col = 1
    @screen.tab
    assert_equal(8, @screen.cursor.col)
  end

  test "backspace" do
    @screen.cursor.col = 3
    @screen.backspace
    assert_equal(2, @screen.cursor.col)
  end

  test "backspace at col 0 stays" do
    @screen.backspace
    assert_equal(0, @screen.cursor.col)
  end

  test "erase_in_display 0 (below)" do
    5.times { |r| @screen.grid[r].each { |c| c.char = "X" } }
    @screen.cursor.row = 2
    @screen.cursor.col = 5
    @screen.erase_in_display(0)

    # Row 2, cols 5-9 should be erased
    assert_equal("X", @screen.grid[2][4].char)
    assert_equal(" ", @screen.grid[2][5].char)
    # Rows 3-4 should be fully erased
    assert_equal(" ", @screen.grid[3][0].char)
    assert_equal(" ", @screen.grid[4][0].char)
    # Rows 0-1 should be untouched
    assert_equal("X", @screen.grid[0][0].char)
    assert_equal("X", @screen.grid[1][0].char)
  end

  test "erase_in_display 2 (all)" do
    5.times { |r| @screen.grid[r].each { |c| c.char = "X" } }
    @screen.erase_in_display(2)
    @screen.grid.each do |row|
      row.each { |cell| assert_equal(" ", cell.char) }
    end
  end

  test "erase_in_line 0 (to right)" do
    @screen.grid[0].each { |c| c.char = "X" }
    @screen.cursor.col = 3
    @screen.erase_in_line(0)
    assert_equal("X", @screen.grid[0][2].char)
    assert_equal(" ", @screen.grid[0][3].char)
    assert_equal(" ", @screen.grid[0][9].char)
  end

  test "erase_in_line 2 (whole line)" do
    @screen.grid[0].each { |c| c.char = "X" }
    @screen.erase_in_line(2)
    @screen.grid[0].each { |cell| assert_equal(" ", cell.char) }
  end

  test "set_graphics SGR reset" do
    @screen.set_graphics([1]) # bold
    @screen.set_graphics([0]) # reset
    @screen.put_char("A")
    assert_equal(false, @screen.grid[0][0].bold)
  end

  test "set_graphics SGR colors" do
    @screen.set_graphics([1, 31, 42]) # bold, fg red, bg green
    @screen.put_char("A")
    cell = @screen.grid[0][0]
    assert_equal(true, cell.bold)
    assert_equal(1, cell.fg)
    assert_equal(2, cell.bg)
  end

  test "set_graphics SGR bright colors" do
    @screen.set_graphics([91, 102]) # bright red fg, bright green bg
    @screen.put_char("A")
    cell = @screen.grid[0][0]
    assert_equal(9, cell.fg)   # 91-90+8 = 9
    assert_equal(10, cell.bg)  # 102-100+8 = 10
  end

  test "set_graphics SGR 256-color" do
    @screen.set_graphics([38, 5, 196]) # fg 256-color
    @screen.put_char("A")
    assert_equal(196, @screen.grid[0][0].fg)
  end

  test "scroll_up" do
    @screen.grid[0][0].char = "A"
    @screen.grid[1][0].char = "B"
    @screen.scroll_up(1)
    assert_equal("B", @screen.grid[0][0].char)
    assert_equal(" ", @screen.grid[4][0].char)
  end

  test "scroll_down" do
    @screen.grid[0][0].char = "A"
    @screen.grid[4][0].char = "Z"
    @screen.scroll_down(1)
    assert_equal(" ", @screen.grid[0][0].char)
    assert_equal("A", @screen.grid[1][0].char)
  end

  test "save_cursor and restore_cursor" do
    @screen.cursor.row = 2
    @screen.cursor.col = 5
    @screen.save_cursor
    @screen.cursor.row = 0
    @screen.cursor.col = 0
    @screen.restore_cursor
    assert_equal(2, @screen.cursor.row)
    assert_equal(5, @screen.cursor.col)
  end

  test "show_cursor and hide_cursor" do
    @screen.hide_cursor
    assert_equal(false, @screen.cursor.visible)
    @screen.show_cursor
    assert_equal(true, @screen.cursor.visible)
  end

  test "reset" do
    @screen.put_char("X")
    @screen.set_graphics([1])
    @screen.reset
    assert_equal(0, @screen.cursor.row)
    assert_equal(0, @screen.cursor.col)
    assert_equal(" ", @screen.grid[0][0].char)
  end

  test "resize grows" do
    @screen.put_char("A")
    @screen.resize(8, 15)
    assert_equal(8, @screen.rows)
    assert_equal(15, @screen.cols)
    assert_equal(8, @screen.grid.size)
    assert_equal(15, @screen.grid[0].size)
    assert_equal("A", @screen.grid[0][0].char)
  end

  test "resize shrinks" do
    @screen.resize(3, 5)
    assert_equal(3, @screen.rows)
    assert_equal(5, @screen.cols)
    assert_equal(3, @screen.grid.size)
    assert_equal(5, @screen.grid[0].size)
  end

  test "insert_lines" do
    @screen.grid[0][0].char = "A"
    @screen.grid[1][0].char = "B"
    @screen.cursor.row = 0
    @screen.insert_lines(1)
    assert_equal(" ", @screen.grid[0][0].char)
    assert_equal("A", @screen.grid[1][0].char)
    assert_equal("B", @screen.grid[2][0].char)
  end

  test "delete_lines" do
    @screen.grid[0][0].char = "A"
    @screen.grid[1][0].char = "B"
    @screen.grid[2][0].char = "C"
    @screen.cursor.row = 0
    @screen.delete_lines(1)
    assert_equal("B", @screen.grid[0][0].char)
    assert_equal("C", @screen.grid[1][0].char)
  end

  test "delete_chars" do
    @screen.grid[0][0].char = "A"
    @screen.grid[0][1].char = "B"
    @screen.grid[0][2].char = "C"
    @screen.cursor.row = 0
    @screen.cursor.col = 0
    @screen.delete_chars(1)
    assert_equal("B", @screen.grid[0][0].char)
    assert_equal("C", @screen.grid[0][1].char)
  end

  test "reverse_index" do
    @screen.cursor.row = 0
    @screen.grid[0][0].char = "A"
    @screen.reverse_index
    assert_equal(0, @screen.cursor.row)
    # Row 0 should now be blank (scrolled down), A moved to row 1
    assert_equal(" ", @screen.grid[0][0].char)
    assert_equal("A", @screen.grid[1][0].char)
  end

  # --- Multicell (OSC 66 text sizing) ---

  test "put_multicell auto width" do
    @screen.put_multicell("A", scale: 2, width: 0, frac_n: 0, frac_d: 0, valign: 0, halign: 0)
    anchor = @screen.grid[0][0]
    assert_equal("A", anchor.char)
    assert_equal(2, anchor.multicell[:cols])
    assert_equal(2, anchor.multicell[:rows])
    assert_equal(:cont, @screen.grid[0][1].multicell)
    assert_equal(:cont, @screen.grid[1][0].multicell)
    assert_equal(:cont, @screen.grid[1][1].multicell)
    assert_equal(2, @screen.cursor.col)
  end

  test "put_multicell explicit width" do
    @screen.put_multicell("Hi", scale: 2, width: 3, frac_n: 0, frac_d: 0, valign: 0, halign: 0)
    anchor = @screen.grid[0][0]
    assert_equal("Hi", anchor.char)
    assert_equal(6, anchor.multicell[:cols])
    assert_equal(2, anchor.multicell[:rows])
    assert_equal(6, @screen.cursor.col)
  end

  test "put_multicell wraps when not enough columns" do
    @screen.cursor.col = 9
    @screen.put_multicell("A", scale: 2, width: 0, frac_n: 0, frac_d: 0, valign: 0, halign: 0)
    # Should have wrapped to next line
    assert_nil(@screen.grid[0][0].multicell)  # row 0 untouched
    assert_equal("A", @screen.grid[1][0].char)
    assert_equal(2, @screen.cursor.col)
  end

  test "place_multicell_block marks all occupied rows dirty (so GUI repaints them)" do
    # Regression: place_multicell_block used to skip mark_dirty entirely,
    # so when a paint tick landed mid-parse — between, say, the title
    # multicell and the body multicells — the GUI only repainted the
    # rows the EARLIER cells had dirtied (e.g. via put_char). Later
    # multicell rows stayed un-dirty and never repainted, producing the
    # "occasional incomplete rendering" the user saw on slide
    # transitions. Every row the multicell claims must end up in
    # @dirty_rows so the next paint tick covers it.
    @screen.dirty_rows.clear
    @screen.put_multicell("A", scale: 3, width: 0, frac_n: 0, frac_d: 0,
                         valign: 0, halign: 0)
    # Scale 3 → 3 rows tall, anchored at row 0 → claims rows 0, 1, 2.
    (0..2).each do |r|
      assert @screen.dirty_rows.include?(r),
             "place_multicell_block must mark row #{r} (within its vertical extent) as dirty"
    end
  end

  test "put_multicell wrap clears the previous multicell's vertical extent" do
    # A scale-4 multicell anchored at (0, 0) claims rows 0..3. If a
    # second multicell wraps off the right edge, advancing the cursor
    # by a single row would land it on row 1 — *inside* the first
    # multicell's vertical claim, so the two would overlap. Wrap should
    # instead skip past the tallest multicell on the current row.
    screen = Echoes::Screen.new(rows: 30, cols: 20)
    screen.cell_pixel_width = 12.0
    screen.glyph_measurer = ->(text, _f, scale, _, _, _bold) { text.length * 12.0 * scale }

    # Place a scale-4 multicell at (0, 0). With 4 chars × scale 4 = 16
    # cells, it claims (0..3, 0..15) → cursor lands at (0, 16).
    screen.put_multicell("text", scale: 4, width: 0, frac_n: 0, frac_d: 0,
                         valign: 0, halign: 0)
    assert_kind_of(Hash, screen.grid[0][0].multicell)
    assert_equal(4, screen.grid[0][0].multicell[:rows])
    assert_equal(16, screen.cursor.col)

    # Second multicell: scale 2 per-grapheme. "mo" fits in the remaining
    # cells (16, 17, 18, 19), then the next grapheme wraps. The wrapped
    # placement should land on row 4 (past the first multicell's
    # vertical claim), not row 1 — that would overlap the title.
    screen.put_multicell("mor", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                         valign: 0, halign: 0)
    assert_kind_of(Hash, screen.grid[0][0].multicell,
                   "first multi-row multicell anchor must still be alive after wrap")
    # The wrap target row: scan row 1..N for the next Hash anchor that
    # the wrapped placement landed on.
    landed_row = (0...30).find { |r| screen.grid[r][0].multicell.is_a?(Hash) && r > 0 }
    assert_equal(4, landed_row,
                 "wrapped placement should land on row 4 (past the scale-4 title's row claim)")
  end

  test "put_multicell stores flip_h / flip_v on the multicell anchor" do
    @screen.put_multicell("A", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                         valign: 0, halign: 0, flip_h: true, flip_v: false)
    mc = @screen.grid[0][0].multicell
    assert_equal true,  mc[:flip_h]
    assert_equal false, mc[:flip_v]
  end

  test "put_multicell defaults flip_h / flip_v to false when not requested" do
    @screen.put_multicell("A", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                         valign: 0, halign: 0)
    mc = @screen.grid[0][0].multicell
    assert_equal false, mc[:flip_h]
    assert_equal false, mc[:flip_v]
  end

  test "put_multicell anchor captures the current paint alpha" do
    # The OSC 7772 cell-alpha path needs the multicell anchor cell to
    # carry @attrs.alpha so the GUI's multicell draw can apply it to
    # the fg colour. Without this, OSC 66 paragraphs (the dominant
    # body-text emit path) bypass the fade entirely.
    @screen.set_paint_alpha(0.4)
    @screen.put_multicell("A", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                         valign: 0, halign: 0)
    assert_in_delta 0.4, @screen.grid[0][0].alpha
  end

  sub_test_case "partial-erase on adjacent-row multicell placements" do
    setup do
      @screen = Echoes::Screen.new(rows: 5, cols: 20)
      @screen.cell_pixel_width = 12.0
      # Stub the host measurer so the family-set-halign-0 branch
      # treats this string as a whole-string proportional anchor
      # (the case the bug occurs on).
      @screen.glyph_measurer = ->(text, _f, scale, _fn, _fd, _bold) { text.length * 12.0 * scale }
    end

    test "lower multicell only claims its own cells; upper anchor stays alive" do
      # Upper: whole-string anchor at (0, 0), 8 chars × scale 2 = 16
      # cols × 2 rows. Conts span (0, 1..15) and (1, 0..15).
      @screen.move_cursor(0, 0)
      @screen.put_multicell("12345678", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                            valign: 0, halign: 0, family: "Helvetica")
      # Lower: 3 chars at (1, 0), 6 cols × 2 rows.
      @screen.move_cursor(1, 0)
      @screen.put_multicell("abc", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                            valign: 0, halign: 0, family: "Helvetica")

      upper = @screen.grid[0][0]
      assert_kind_of(Hash, upper.multicell,
                     "upper anchor must survive a partial overlap on its cont row")
      assert_equal("12345678", upper.char)
      assert_equal(16, upper.multicell[:cols])

      lower = @screen.grid[1][0]
      assert_kind_of(Hash, lower.multicell)
      assert_equal("abc", lower.char)
      assert_equal(6, lower.multicell[:cols])

      # Cells the lower anchor genuinely claimed are :cont of the
      # lower placement (it owns row 1 cols 0..5).
      (1..5).each do |col|
        assert_equal(:cont, @screen.grid[1][col].multicell,
                     "row 1 col #{col} should belong to the lower placement")
      end
      # Cells beyond the lower's reach stay :cont of the upper anchor's
      # original rect — its drawAtPoint still paints those pixels.
      (6..15).each do |col|
        assert_equal(:cont, @screen.grid[1][col].multicell,
                     "row 1 col #{col} should still be :cont of the upper anchor")
      end
    end

    test "same-row placement fully erases the prior multicell (full-erase branch)" do
      @screen.move_cursor(0, 0)
      @screen.put_multicell("12345678", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                            valign: 0, halign: 0, family: "Helvetica")
      # Second placement at the same row but offset by 4 cols. Its rect
      # covers cells (0, 4..9) which include the upper's :cont cells on
      # the SAME row as the upper anchor (row 0). Same-row → full erase.
      @screen.move_cursor(0, 4)
      @screen.put_multicell("xy", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                            valign: 0, halign: 0, family: "Helvetica")

      assert_nil(@screen.grid[0][0].multicell,
                 "the upper anchor cell should be fully erased — same-row replacement")
      # The new anchor is what's left at (0, 4).
      assert_kind_of(Hash, @screen.grid[0][4].multicell)
      assert_equal("xy", @screen.grid[0][4].char)
    end

    test "put_char into a same-row continuation full-erases the upper multicell" do
      # Establish a wide multicell anchor.
      @screen.move_cursor(0, 0)
      @screen.put_multicell("12345678", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                            valign: 0, halign: 0, family: "Helvetica")
      # Plain char on a :cont cell sitting on the SAME row as the anchor:
      # the multicell's glyph rect is being broken horizontally, so the
      # whole anchor is replaced by the new single character (same-row
      # branch of partial-erase falls through to full-erase).
      @screen.move_cursor(0, 5)
      @screen.put_char("X")

      assert_nil(@screen.grid[0][0].multicell,
                 "same-row put_char into a cont must trigger full erase of the upper multicell")
      assert_equal("X", @screen.grid[0][5].char)
    end

    test "put_kitty_image takes an image that carries a CGImage and no RGBA" do
      screen = Echoes::Screen.new(rows: 5, cols: 10)
      screen.cell_pixel_width = 10.0
      screen.cell_pixel_height = 20.0
      screen.put_kitty_image(image: {cg_image: Object.new, width: 20, height: 40})
      assert_equal 1, screen.placements.size
      assert_equal [2, 2], [screen.placements.first[:cell_cols], screen.placements.first[:cell_rows]]
    end

    test "put_kitty_image inside a bg multicell leaves the bg anchor and prior text anchors alive" do
      # The repro: a slide with a theme bg image (full-screen kitty
      # multicell at (0, 0)), a heading, a paragraph, then an `<img>`
      # placed below. Pre-fix put_kitty_image full-erased the first
      # :cont cell of the bg, cascading up to the bg anchor and wiping
      # the entire 80x30 rect — taking the heading + paragraph anchors
      # placed before the `<img>` with it.
      screen = Echoes::Screen.new(rows: 30, cols: 80)
      screen.cell_pixel_width = 12.0
      screen.cell_pixel_height = 24.0
      screen.glyph_measurer = ->(text, _f, scale, _fn, _fd, _bold) { text.length * 12.0 * scale }
      # Bg image at (0, 0), full screen.
      screen.move_cursor(0, 0)
      screen.put_kitty_image(rgba: "\x00" * 8, width: 2, height: 2,
                             cells_w: 80, cells_h: 30, suppress_cursor: true,
                             image_id: 1, z_index: -1)
      # Heading anchor at row 2 — halign=2 keeps "Title" as a single
      # whole-string anchor (the codepath an OSC 66 `h=2` heading uses).
      screen.move_cursor(2, 10)
      screen.put_multicell("Title", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                            valign: 0, halign: 2, family: nil)
      # Now place a second kitty image at (10, 30) over the bg's cont
      # cells. Must NOT wipe the bg anchor or the Title anchor.
      screen.move_cursor(10, 30)
      screen.put_kitty_image(rgba: "\x00" * 8, width: 2, height: 2,
                             cells_w: 8, cells_h: 4, suppress_cursor: true,
                             image_id: 2, z_index: 0)

      bg = screen.grid[0][0]
      assert_kind_of(Hash, bg.multicell,
                     "bg image anchor must survive a smaller kitty image placed inside its rect")
      assert_equal(80, bg.multicell[:cols])

      title = screen.grid[2][10]
      assert_kind_of(Hash, title.multicell,
                     "Title anchor placed before the <img> must survive the <img> placement")
      assert_equal("Title", title.char)

      img2 = screen.grid[10][30]
      assert_kind_of(Hash, img2.multicell)
      assert_equal(8, img2.multicell[:cols])
      assert_equal(4, img2.multicell[:rows])
    end

    test "put_char into a different-row continuation leaves the upper anchor alive" do
      # Full-screen multicell anchor (the kitty background image case):
      # 16 cols × 4 rows anchored at (0, 0). cont cells span the rest
      # of the rect.
      @screen.move_cursor(0, 0)
      @screen.put_multicell(" ", scale: 1, width: 0, frac_n: 0, frac_d: 0,
                            valign: 0, halign: 0, family: nil)
      # Inject a bigger rect manually — put_multicell with scale 1 only
      # claims one cell; for the bug we need a multi-row rect.
      @screen.grid[0][0].multicell = { cols: 16, rows: 4, scale: 1, frac_n: 0,
                                       frac_d: 0, valign: 0, halign: 0,
                                       family: nil, flip_h: false, flip_v: false }
      (0..3).each { |r| (0..15).each { |c| next if r == 0 && c == 0; @screen.grid[r][c].multicell = :cont } }

      # Now plain text writes (the page-indicator path) land on row 3 —
      # which is a :cont of a DIFFERENT row's anchor.
      @screen.move_cursor(3, 10)
      @screen.put_char("X")

      anchor = @screen.grid[0][0]
      assert_kind_of(Hash, anchor.multicell,
                     "background multicell anchor must survive plain text writes on its cont rows")
      assert_equal(16, anchor.multicell[:cols])
      assert_equal("X", @screen.grid[3][10].char)
      assert_nil(@screen.grid[3][10].multicell,
                 "the overwritten cell drops out of the multicell")
    end
  end

  test "put_multicell discards block larger than screen" do
    @screen.put_multicell("A", scale: 6, width: 2, frac_n: 0, frac_d: 0, valign: 0, halign: 0)
    # 6*2=12 cols > 10, should be discarded
    assert_nil(@screen.grid[0][0].multicell)
  end

  test "put_char erases multicell" do
    @screen.put_multicell("A", scale: 2, width: 0, frac_n: 0, frac_d: 0, valign: 0, halign: 0)
    # Overwrite a cell within the multicell block
    @screen.cursor.row = 0
    @screen.cursor.col = 1
    @screen.put_char("X")
    # Entire multicell should be erased
    assert_nil(@screen.grid[0][0].multicell)
    assert_nil(@screen.grid[1][0].multicell)
    assert_nil(@screen.grid[1][1].multicell)
    # The overwritten cell has the new char
    assert_equal("X", @screen.grid[0][1].char)
  end

  test "put_multicell multiple graphemes in auto width" do
    @screen.put_multicell("AB", scale: 2, width: 0, frac_n: 0, frac_d: 0, valign: 0, halign: 0)
    # A at (0,0), B at (0,2)
    assert_equal("A", @screen.grid[0][0].char)
    assert_equal(2, @screen.grid[0][0].multicell[:cols])
    assert_equal("B", @screen.grid[0][2].char)
    assert_equal(2, @screen.grid[0][2].multicell[:cols])
    assert_equal(4, @screen.cursor.col)
  end

  test "put_multicell with family but no halign reserves the measured width" do
    # 12px per character on 8px cells: "Hello" measures 60px, which is
    # ceil(60 / 8) = 8 cells, narrower than the cell-grid count of
    # scale 2 × 5 characters = 10. The next run starts where the glyphs
    # end instead of 2 cells further right.
    @screen.cell_pixel_width = 8.0
    @screen.glyph_measurer = ->(text, _family, _scale, _frac_n, _frac_d, _bold) { text.length * 12.0 }

    @screen.put_multicell("Hello", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                          valign: 0, halign: 0, family: "Noto Serif")

    anchor = @screen.grid[0][0]
    assert_equal("Hello", anchor.char, "anchor stores the whole string, not per-grapheme")
    assert_equal(8, anchor.multicell[:cols])
    assert_equal(2, anchor.multicell[:rows])
    assert_equal("Noto Serif", anchor.multicell[:family])
    assert_equal(:cont, @screen.grid[0][1].multicell)
    assert_equal(:cont, @screen.grid[0][7].multicell)
    assert_equal(8, @screen.cursor.col)
  end

  test "put_multicell with family and grid reserves cell-grid columns, ignoring measure" do
    # `grid: true` lays out at `scale × source_chars`, the count the
    # auto-width branch produces, whatever the font measures. Lines of
    # the same display width then end at the same column, which a
    # code block's background needs.
    @screen.cell_pixel_width = 8.0
    @screen.glyph_measurer = ->(text, _family, _scale, _frac_n, _frac_d, _bold) { text.length * 12.0 }

    @screen.put_multicell("Hello", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                          valign: 0, halign: 0, family: "Noto Serif", grid: true)

    anchor = @screen.grid[0][0]
    assert_equal("Hello", anchor.char, "anchor stores the whole string, not per-grapheme")
    assert_equal(10, anchor.multicell[:cols])
    assert_equal(:cont, @screen.grid[0][9].multicell)
    assert_equal(10, @screen.cursor.col)
  end

  test "put_multicell with family measures a bold run with the bold font" do
    # The renderer draws a bold cell with the bold variant of the
    # family, which is wider; measuring it with the regular font
    # reserves too few cells and the next run draws over its end.
    @screen.cell_pixel_width = 8.0
    @screen.glyph_measurer = ->(text, _f, _s, _fn, _fd, bold) { text.length * (bold ? 14.0 : 12.0) }

    @screen.set_graphics([1])
    @screen.put_multicell("Hello", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                          valign: 0, halign: 0, family: "Noto Serif")

    # 5 × 14px = 70px → ceil(70 / 8) = 9 cells, not the regular 8.
    assert_equal(9, @screen.grid[0][0].multicell[:cols])
  end

  test "put_multicell with family reserves at most the cell-grid count" do
    # A font wider than the grid measures more cells than
    # `scale × source_chars`. Reserving them would push the rest of a
    # line laid out in grid columns past the right edge, so the run
    # keeps the grid count and its glyphs overhang as before.
    @screen = Echoes::Screen.new(rows: 5, cols: 12)
    @screen.cell_pixel_width = 8.0
    @screen.glyph_measurer = ->(text, _f, _s, _fn, _fd, _bold) { text.length * 20.0 }

    @screen.put_multicell("Hello", scale: 1, width: 0, frac_n: 0, frac_d: 0,
                          valign: 0, halign: 0, family: "Wide")
    @screen.put_multicell("World", scale: 1, width: 0, frac_n: 0, frac_d: 0,
                          valign: 0, halign: 0, family: "Wide")

    assert_equal(5, @screen.grid[0][0].multicell[:cols])
    assert_equal("World", @screen.grid[0][5].char)
  end

  test "put_multicell with family falls back to the cell grid when the measure is not finite" do
    @screen.cell_pixel_width = 8.0
    @screen.glyph_measurer = ->(_text, _f, _s, _fn, _fd, _bold) { Float::NAN }

    @screen.put_multicell("Hello", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                          valign: 0, halign: 0, family: "Broken")

    assert_equal(10, @screen.grid[0][0].multicell[:cols])
  end

  test "put_multicell with family but no glyph_measurer falls back to per-grapheme" do
    # Without a measurer, the proportional path can't run; we keep
    # the legacy monospace cell-reservation per grapheme.
    @screen.put_multicell("AB", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                          valign: 0, halign: 0, family: "Noto Serif")
    assert_equal("A", @screen.grid[0][0].char)
    assert_equal("B", @screen.grid[0][2].char)
    assert_equal(4, @screen.cursor.col)
  end

  test "put_multicell with halign != 0 lays the whole string out as one block" do
    @screen = Echoes::Screen.new(rows: 5, cols: 20)
    @screen.put_multicell("Hi", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                          valign: 0, halign: 2)
    anchor = @screen.grid[0][0]
    # source_chars = 2 ("Hi"), scale = 2 → block 4 cells wide.
    # Without halign this would be two 2-cell blocks; with halign=2
    # the whole string is one block so the renderer has 4 cells of
    # space to center the glyphs in.
    assert_equal("Hi", anchor.char)
    assert_equal(4, anchor.multicell[:cols])
    assert_equal(2, anchor.multicell[:halign])
    assert_equal(:cont, @screen.grid[0][1].multicell)
    assert_equal(:cont, @screen.grid[0][2].multicell)
    assert_equal(:cont, @screen.grid[0][3].multicell)
    assert_equal(4, @screen.cursor.col)
  end

  test "put_multicell with halign + proportional widens block to fit measured glyphs" do
    @screen = Echoes::Screen.new(rows: 5, cols: 30)
    @screen.cell_pixel_width = 8.0
    # Stub: each char measures 30px (wider than 2 cells at scale=2,
    # which would be 16px). source_chars=5 → 5*2=10 cells; measured
    # width = 5*30 = 150px → ceil(150/8) = 19 cells. Block must be
    # max(10, 19) = 19 so the proportional glyphs fit.
    @screen.glyph_measurer = ->(text, _f, _s, _, _, _bold) { text.length * 30.0 }

    @screen.put_multicell("Hello", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                          valign: 0, halign: 2, family: "BigFont")
    anchor = @screen.grid[0][0]
    assert_equal("Hello", anchor.char)
    assert_equal(19, anchor.multicell[:cols])
  end

  test "put_multicell with halign + proportional uses s × source_chars when that's wider" do
    @screen = Echoes::Screen.new(rows: 5, cols: 30)
    @screen.cell_pixel_width = 8.0
    # Stub: each char measures only 8px (1 cell). source_chars=5 →
    # s × source_chars = 5*2 = 10 cells; measured = 5*8 = 40px → 5
    # cells. max(10, 5) = 10. Block stays at 10 cells so the
    # narrow glyphs are centered with margins on both sides.
    @screen.glyph_measurer = ->(text, _f, _s, _, _, _bold) { text.length * 8.0 }

    @screen.put_multicell("Hello", scale: 2, width: 0, frac_n: 0, frac_d: 0,
                          valign: 0, halign: 2, family: "TightFont")
    anchor = @screen.grid[0][0]
    assert_equal(10, anchor.multicell[:cols])
  end

  # --- put_kitty_image (Kitty graphics protocol → multicell anchor) ---

  test "put_kitty_image reserves a multicell anchor and records a placement" do
    @screen = Echoes::Screen.new(rows: 10, cols: 30)
    @screen.cell_pixel_width  = 10.0
    @screen.cell_pixel_height = 20.0
    rgba = "\xFF".b * (40 * 60 * 4)  # 40×60 px image, junk RGBA
    @screen.put_kitty_image(rgba: rgba, width: 40, height: 60)
    anchor = @screen.grid[0][0]
    # 40px / 10px = 4 cell cols; 60px / 20px = 3 cell rows.
    assert_equal 4, anchor.multicell[:cols]
    assert_equal 3, anchor.multicell[:rows]
    assert_equal :cont, @screen.grid[0][1].multicell
    assert_equal :cont, @screen.grid[2][3].multicell
    # The bitmap itself now lives on screen.placements, not in
    # the cell — the GUI's re-blit pass draws it on top of cells.
    pl = @screen.placements.first
    assert_equal 40, pl[:image][:width]
    assert_equal 60, pl[:image][:height]
  end

  test "put_kitty_image cells_w/cells_h override natural pixel sizing" do
    @screen = Echoes::Screen.new(rows: 10, cols: 30)
    @screen.cell_pixel_width  = 10.0
    @screen.cell_pixel_height = 20.0
    rgba = "\x00".b * (40 * 60 * 4)
    @screen.put_kitty_image(rgba: rgba, width: 40, height: 60,
                            cells_w: 6, cells_h: 2)
    anchor = @screen.grid[0][0]
    assert_equal 6, anchor.multicell[:cols]
    assert_equal 2, anchor.multicell[:rows]
  end

  test "put_kitty_image advances cursor to the row after the image" do
    @screen = Echoes::Screen.new(rows: 10, cols: 30)
    @screen.cell_pixel_width  = 10.0
    @screen.cell_pixel_height = 20.0
    rgba = "\x00".b * (20 * 40 * 4)
    @screen.put_kitty_image(rgba: rgba, width: 20, height: 40)
    # Image is 2x2 cells starting at (0,0); cursor lands at (2, 0).
    assert_equal 2, @screen.cursor.row
    assert_equal 0, @screen.cursor.col
  end

  test "put_kitty_image with suppress_cursor leaves the cursor where it was" do
    @screen = Echoes::Screen.new(rows: 10, cols: 30)
    @screen.cell_pixel_width  = 10.0
    @screen.cell_pixel_height = 20.0
    @screen.cursor.row = 4
    @screen.cursor.col = 5
    rgba = "\x00".b * (20 * 40 * 4)
    @screen.put_kitty_image(rgba: rgba, width: 20, height: 40,
                            suppress_cursor: true)
    assert_equal 4, @screen.cursor.row
    assert_equal 5, @screen.cursor.col
  end

  test "put_kitty_image with suppress_cursor does NOT scroll when image overflows the bottom" do
    @screen = Echoes::Screen.new(rows: 10, cols: 30)
    @screen.cell_pixel_width  = 10.0
    @screen.cell_pixel_height = 20.0
    # Mark row 0 so we can detect if a scroll discarded it.
    @screen.cursor.row = 0
    @screen.cursor.col = 0
    @screen.put_char('A')
    # Now drop a 6-cell-tall image at row 7 — naive math would say
    # 7+6=13 > 10, scroll up 3 rows, dragging 'A' off-screen.
    @screen.cursor.row = 7
    @screen.cursor.col = 0
    rgba = "\x00".b * (30 * 120 * 4)  # 3 cells wide × 6 cells tall
    @screen.put_kitty_image(rgba: rgba, width: 30, height: 120,
                            suppress_cursor: true)
    assert_equal 'A', @screen.grid[0][0].char, "row 0 must survive — no scroll"
    assert_equal 7, @screen.cursor.row, "cursor must not move"
    assert_equal 0, @screen.cursor.col
    # Image IS placed at the cursor; the part that fits gets reserved
    # as multicell, the rest renders via the GUI's blit pass and
    # clips at the pane edge.
    assert_not_nil @screen.grid[7][0].multicell, "image must be placed at the cursor"
    assert_equal 1, @screen.placements.size, "placement must be recorded for the blit pass"
    # Placement entry carries the FULL extent so the GUI draws the
    # unclipped image (overflow pixels fall outside the pane rect).
    assert_equal 6, @screen.placements.first[:cell_rows]
    assert_equal 3, @screen.placements.first[:cell_cols]
  end

  test "put_kitty_image with suppress_cursor only reserves multicell cells inside the grid" do
    @screen = Echoes::Screen.new(rows: 10, cols: 30)
    @screen.cell_pixel_width  = 10.0
    @screen.cell_pixel_height = 20.0
    @screen.cursor.row = 8   # only 2 rows fit before the bottom edge
    @screen.cursor.col = 0
    rgba = "\x00".b * (30 * 120 * 4)  # 3 cells wide × 6 cells tall
    @screen.put_kitty_image(rgba: rgba, width: 30, height: 120,
                            suppress_cursor: true)
    # Rows 8 and 9 are reserved as multicell (anchor + continuations);
    # everything past row 9 doesn't exist in the grid.
    assert_kind_of Hash, @screen.grid[8][0].multicell
    assert_equal :cont,  @screen.grid[9][0].multicell
    assert_equal 2, @screen.grid.size - 8, "grid only has 2 more rows"
  end

  test "put_kitty_image without suppress_cursor still scrolls to fit (slide-mode opt-in only)" do
    @screen = Echoes::Screen.new(rows: 10, cols: 30)
    @screen.cell_pixel_width  = 10.0
    @screen.cell_pixel_height = 20.0
    @screen.cursor.row = 0
    @screen.cursor.col = 0
    @screen.put_char('A')
    @screen.cursor.row = 7
    @screen.cursor.col = 0
    rgba = "\x00".b * (30 * 120 * 4)  # 3 × 6 cells
    @screen.put_kitty_image(rgba: rgba, width: 30, height: 120)
    refute_equal 'A', @screen.grid[0][0].char,
                 "without C=1, the auto-scroll-to-fit should have dragged 'A' off-screen"
  end

  test "put_kitty_image records a placement entry" do
    @screen = Echoes::Screen.new(rows: 10, cols: 30)
    @screen.cell_pixel_width  = 10.0
    @screen.cell_pixel_height = 20.0
    @screen.cursor.row = 2
    @screen.cursor.col = 4
    rgba = "\x00".b * (30 * 60 * 4)  # 3 × 3 cells
    @screen.put_kitty_image(rgba: rgba, width: 30, height: 60,
                            image_id: '42', px_x_offset: 5, px_y_offset: 7,
                            suppress_cursor: true)
    assert_equal 1, @screen.placements.size
    p = @screen.placements.first
    assert_equal '42', p[:image_id]
    assert_equal 2,    p[:anchor_row]
    assert_equal 4,    p[:anchor_col]
    assert_equal 3,    p[:cell_cols]
    assert_equal 3,    p[:cell_rows]
    assert_equal 5,    p[:x_off]
    assert_equal 7,    p[:y_off]
    assert_equal rgba, p[:image][:rgba]
    assert_equal 30,   p[:image][:width]
    assert_equal 60,   p[:image][:height]
    assert_equal 0,    p[:z_index]   # default
  end

  test "put_kitty_image records z_index on the placement entry" do
    @screen = Echoes::Screen.new(rows: 10, cols: 30)
    @screen.cell_pixel_width  = 10.0
    @screen.cell_pixel_height = 20.0
    rgba = "\x00".b * (10 * 20 * 4)
    @screen.put_kitty_image(rgba: rgba, width: 10, height: 20,
                            image_id: 'bg', z_index: -1, suppress_cursor: true)
    assert_equal(-1, @screen.placements.first[:z_index])

    @screen.cursor.col = 5
    @screen.put_kitty_image(rgba: rgba, width: 10, height: 20,
                            image_id: 'fg', z_index: 3, suppress_cursor: true)
    assert_equal 3, @screen.placements.last[:z_index]
  end

  test "scroll_up shifts placement anchor_row and drops fully-offscreen entries" do
    @screen = Echoes::Screen.new(rows: 10, cols: 30)
    @screen.cell_pixel_width  = 10.0
    @screen.cell_pixel_height = 20.0
    @screen.cursor.row = 1
    @screen.cursor.col = 0
    rgba = "\x00".b * (20 * 40 * 4)  # 2 × 2 cells
    @screen.put_kitty_image(rgba: rgba, width: 20, height: 40,
                            image_id: 'A', suppress_cursor: true)
    assert_equal 1, @screen.placements.first[:anchor_row]
    @screen.scroll_up(1)
    assert_equal 0, @screen.placements.first[:anchor_row]
    # Two more rows of scroll → anchor at -2, cell_rows=2, so it
    # fully exits the visible area and should be dropped.
    @screen.scroll_up(2)
    assert_empty @screen.placements
  end

  test "erase_in_display(2) clears the placement list" do
    @screen = Echoes::Screen.new(rows: 10, cols: 30)
    @screen.cell_pixel_width  = 10.0
    @screen.cell_pixel_height = 20.0
    rgba = "\x00".b * (20 * 40 * 4)
    @screen.put_kitty_image(rgba: rgba, width: 20, height: 40,
                            image_id: 'A', suppress_cursor: true)
    assert_equal 1, @screen.placements.size
    @screen.erase_in_display(2)
    assert_empty @screen.placements
  end

  test "reset clears the placement list" do
    @screen = Echoes::Screen.new(rows: 10, cols: 30)
    @screen.cell_pixel_width  = 10.0
    @screen.cell_pixel_height = 20.0
    rgba = "\x00".b * (20 * 40 * 4)
    @screen.put_kitty_image(rgba: rgba, width: 20, height: 40,
                            image_id: 'A', suppress_cursor: true)
    refute_empty @screen.placements
    @screen.reset
    assert_empty @screen.placements
  end

  test "put_kitty_image discards an image that's larger than the screen" do
    @screen = Echoes::Screen.new(rows: 5, cols: 10)
    @screen.cell_pixel_width  = 10.0
    @screen.cell_pixel_height = 20.0
    # 200px wide / 10px-per-cell = 20 cells > 10 col limit.
    rgba = "\x00".b * (200 * 100 * 4)
    @screen.put_kitty_image(rgba: rgba, width: 200, height: 100)
    assert_nil @screen.grid[0][0].multicell
  end

  # --- to_text ---

  test "to_text on empty screen" do
    assert_equal("", @screen.to_text)
  end

  test "to_text with single line" do
    "Hello".each_char { |c| @screen.put_char(c) }
    assert_equal("Hello", @screen.to_text)
  end

  test "to_text with multiple lines" do
    "AB".each_char { |c| @screen.put_char(c) }
    @screen.carriage_return
    @screen.line_feed
    "CD".each_char { |c| @screen.put_char(c) }
    assert_equal("AB\nCD", @screen.to_text)
  end

  test "to_text strips trailing spaces per line" do
    @screen.put_char("A")
    # rest of row 0 is spaces — should be stripped
    assert_equal("A", @screen.to_text)
  end

  test "to_text strips trailing blank lines" do
    @screen.put_char("X")
    # rows 1-4 are all blank — should be stripped
    text = @screen.to_text
    assert_false(text.end_with?("\n"))
    assert_equal("X", text)
  end

  test "to_text with wide characters" do
    @screen.put_char("\u{3042}") # あ (width 2)
    @screen.put_char("B")
    assert_equal("\u{3042} B", @screen.to_text)
  end

  # --- selected_text ---

  test "selected_text single line" do
    "Hello World".each_char { |c| @screen.put_char(c) }
    # row 0 is "Hello Worl" (10 cols), row 1 is "d"
    assert_equal("llo W", @screen.selected_text(0, 2, 0, 6))
  end

  test "selected_text multi-line" do
    "ABCDEFGHIJ".each_char { |c| @screen.put_char(c) }
    @screen.carriage_return
    @screen.line_feed
    "KLMNOPQRST".each_char { |c| @screen.put_char(c) }
    @screen.carriage_return
    @screen.line_feed
    "UVWXYZ".each_char { |c| @screen.put_char(c) }
    # row 0: "ABCDEFGHIJ", row 1: "KLMNOPQRST", row 2: "UVWXYZ    "
    text = @screen.selected_text(0, 5, 2, 3)
    assert_equal("FGHIJ\nKLMNOPQRST\nUVWX", text)
  end

  test "selected_text single cell" do
    "ABC".each_char { |c| @screen.put_char(c) }
    assert_equal("B", @screen.selected_text(0, 1, 0, 1))
  end

  test "selected_text strips trailing spaces" do
    "Hi".each_char { |c| @screen.put_char(c) }
    @screen.carriage_return
    @screen.line_feed
    "Bye".each_char { |c| @screen.put_char(c) }
    # Select from col 0 to col 9 (full lines)
    text = @screen.selected_text(0, 0, 1, 9)
    assert_equal("Hi\nBye", text)
  end

  test "selected_text entire row" do
    "ABCDEFGHIJ".each_char { |c| @screen.put_char(c) }
    assert_equal("ABCDEFGHIJ", @screen.selected_text(0, 0, 0, 9))
  end

  # --- word_boundaries_at ---

  test "word_boundaries_at selects word" do
    "foo bar".each_char { |c| @screen.put_char(c) }
    assert_equal([0, 2], @screen.word_boundaries_at(0, 1))
  end

  test "word_boundaries_at at word start" do
    "foo bar".each_char { |c| @screen.put_char(c) }
    assert_equal([0, 2], @screen.word_boundaries_at(0, 0))
  end

  test "word_boundaries_at at word end" do
    "foo bar".each_char { |c| @screen.put_char(c) }
    assert_equal([0, 2], @screen.word_boundaries_at(0, 2))
  end

  test "word_boundaries_at second word" do
    "foo bar".each_char { |c| @screen.put_char(c) }
    assert_equal([4, 6], @screen.word_boundaries_at(0, 5))
  end

  test "word_boundaries_at on space between words" do
    "foo bar".each_char { |c| @screen.put_char(c) }
    # Single space at col 3, bounded by word chars on both sides
    assert_equal([3, 3], @screen.word_boundaries_at(0, 3))
  end

  test "word_boundaries_at on trailing spaces" do
    "foo".each_char { |c| @screen.put_char(c) }
    # Cols 3-9 are all default spaces
    assert_equal([3, 9], @screen.word_boundaries_at(0, 5))
  end

  test "word_boundaries_at with punctuation" do
    "foo(bar)".each_char { |c| @screen.put_char(c) }
    # "foo" is word class, "(" is other class, "bar" is word, ")" is other
    assert_equal([0, 2], @screen.word_boundaries_at(0, 0))
    assert_equal([3, 3], @screen.word_boundaries_at(0, 3))
    assert_equal([4, 6], @screen.word_boundaries_at(0, 4))
    assert_equal([7, 7], @screen.word_boundaries_at(0, 7))
  end

  test "word_boundaries_at with underscore" do
    "foo_bar x".each_char { |c| @screen.put_char(c) }
    # underscore is a word char
    assert_equal([0, 6], @screen.word_boundaries_at(0, 3))
  end

  test "word_boundaries_at out of bounds" do
    assert_nil(@screen.word_boundaries_at(-1, 0))
    assert_nil(@screen.word_boundaries_at(0, 20))
  end

  # --- Pending wrap (deferred wrap) ---

  test "pending wrap cleared by cursor movement" do
    10.times { |i| @screen.put_char(("A".ord + i).chr) }
    assert_true(@screen.pending_wrap)

    @screen.move_cursor_backward(1)
    assert_false(@screen.pending_wrap)
    assert_equal(8, @screen.cursor.col)  # moved back from col 9
  end

  test "pending wrap cleared by carriage return" do
    10.times { |i| @screen.put_char(("A".ord + i).chr) }
    assert_true(@screen.pending_wrap)

    @screen.carriage_return
    assert_false(@screen.pending_wrap)
    assert_equal(0, @screen.cursor.col)
    assert_equal(0, @screen.cursor.row)  # no wrap happened
  end

  test "pending wrap cleared by backspace" do
    10.times { |i| @screen.put_char(("A".ord + i).chr) }
    assert_true(@screen.pending_wrap)

    @screen.backspace
    assert_false(@screen.pending_wrap)
    assert_equal(8, @screen.cursor.col)
  end

  test "pending wrap saved and restored with cursor" do
    10.times { |i| @screen.put_char(("A".ord + i).chr) }
    assert_true(@screen.pending_wrap)

    @screen.save_cursor
    @screen.carriage_return  # clears pending_wrap
    assert_false(@screen.pending_wrap)

    @screen.restore_cursor
    assert_true(@screen.pending_wrap)
    assert_equal(9, @screen.cursor.col)
  end

  test "repeat_char repeats the last printed character" do
    @screen = Echoes::Screen.new(rows: 5, cols: 10)
    @screen.put_char('A')
    @screen.repeat_char(3)
    assert_equal('A', @screen.grid[0][0].char)
    assert_equal('A', @screen.grid[0][1].char)
    assert_equal('A', @screen.grid[0][2].char)
    assert_equal('A', @screen.grid[0][3].char)
    assert_equal(4, @screen.cursor.col)
  end

  test "repeat_char does nothing when no character has been printed" do
    @screen = Echoes::Screen.new(rows: 5, cols: 10)
    @screen.repeat_char(3)
    assert_equal(0, @screen.cursor.col)
    assert_equal(' ', @screen.grid[0][0].char)
  end

  test "resize reflows wrapped lines when widening" do
    @screen = Echoes::Screen.new(rows: 5, cols: 5)
    # Write "ABCDEFGH" which wraps at col 5
    "ABCDEFGH".each_char { |c| @screen.put_char(c) }
    assert_equal('A', @screen.grid[0][0].char)
    assert_equal('F', @screen.grid[1][0].char)

    @screen.resize(5, 10)
    # After reflow, "ABCDEFGH" should be on a single row
    assert_equal('A', @screen.grid[0][0].char)
    assert_equal('H', @screen.grid[0][7].char)
    assert_equal(' ', @screen.grid[1][0].char)
  end

  test "resize reflows lines when narrowing" do
    @screen = Echoes::Screen.new(rows: 5, cols: 10)
    "ABCDEFGH".each_char { |c| @screen.put_char(c) }
    assert_equal(0, @screen.cursor.row)

    @screen.resize(5, 4)
    # "ABCDEFGH" rewraps into 2 rows of 4; cursor stays visible
    # First wrapped row may go to scrollback; verify content is preserved
    assert_equal('E', @screen.grid[0][0].char)
    assert_equal('H', @screen.grid[0][3].char)
    # ABCD is in scrollback
    assert_equal('A', @screen.scrollback.last[0].char)
    assert_equal('D', @screen.scrollback.last[3].char)
  end

  test "resize does not reflow hard newlines" do
    @screen = Echoes::Screen.new(rows: 5, cols: 5)
    "AB".each_char { |c| @screen.put_char(c) }
    @screen.carriage_return
    @screen.line_feed
    "CD".each_char { |c| @screen.put_char(c) }

    @screen.resize(5, 10)
    # AB and CD should remain on separate rows (hard newline)
    assert_equal('A', @screen.grid[0][0].char)
    assert_equal('B', @screen.grid[0][1].char)
    assert_equal(' ', @screen.grid[0][2].char)
    assert_equal('C', @screen.grid[1][0].char)
    assert_equal('D', @screen.grid[1][1].char)
  end

  test "combining character merges with preceding cell" do
    @screen = Echoes::Screen.new(rows: 5, cols: 10)
    @screen.put_char('e')
    @screen.put_char("\u{0301}")  # combining acute accent
    assert_equal("e\u{0301}", @screen.grid[0][0].char)
    assert_equal(1, @screen.cursor.col)
  end

  test "multiple combining characters stack on same cell" do
    @screen = Echoes::Screen.new(rows: 5, cols: 10)
    @screen.put_char('o')
    @screen.put_char("\u{0308}")  # combining diaeresis
    @screen.put_char("\u{0301}")  # combining acute accent
    assert_equal("o\u{0308}\u{0301}", @screen.grid[0][0].char)
    assert_equal(1, @screen.cursor.col)
  end

  test "combining character at start of line does not crash" do
    @screen = Echoes::Screen.new(rows: 5, cols: 10)
    @screen.put_char("\u{0301}")  # combining accent with no base
    # Should merge with the space in cell 0
    assert_equal(" \u{0301}", @screen.grid[0][0].char)
    assert_equal(0, @screen.cursor.col)
  end

  test "SGR with no parameters resets attributes" do
    @screen.set_graphics([1])  # bold on
    @screen.put_char('B')
    assert_equal(true, @screen.grid[0][0].bold)

    @screen.set_graphics([nil])  # \e[m — empty param becomes nil
    @screen.put_char('N')
    assert_equal(false, @screen.grid[0][1].bold)
  end

  # --- grid.size == rows invariant (regression: draw_pane_content crash) ---

  test "grid size matches rows after switch to alt screen" do
    @screen.switch_to_alt_screen
    assert_equal(@screen.rows, @screen.grid.size)
  end

  test "grid size matches rows after switch back to main screen" do
    @screen.switch_to_alt_screen
    @screen.switch_to_main_screen
    assert_equal(@screen.rows, @screen.grid.size)
  end

  test "grid size matches rows after resize in alt screen" do
    @screen.switch_to_alt_screen
    @screen.resize(30, 100)
    assert_equal(30, @screen.grid.size)
    assert_equal(@screen.rows, @screen.grid.size)
  end

  test "grid size matches rows after resize then switch to alt screen" do
    @screen.resize(10, 20)
    @screen.switch_to_alt_screen
    assert_equal(10, @screen.grid.size)
    assert_equal(@screen.rows, @screen.grid.size)
  end

  test "grid size matches rows after resize in alt screen then switch back" do
    @screen.switch_to_alt_screen
    @screen.resize(12, 40)
    @screen.switch_to_main_screen
    assert_equal(@screen.rows, @screen.grid.size)
  end

  test "switch to alt screen marks all rows dirty" do
    @screen.clear_dirty
    assert(@screen.dirty_rows.empty?)

    @screen.switch_to_alt_screen
    assert_equal((0...5).to_a.to_set, @screen.dirty_rows)
  end

  test "switch to main screen marks all rows dirty" do
    @screen.switch_to_alt_screen
    @screen.clear_dirty
    assert(@screen.dirty_rows.empty?)

    @screen.switch_to_main_screen
    assert_equal((0...5).to_a.to_set, @screen.dirty_rows)
  end

  # --- put_styled_segments (native prompt rendering) ---

  test "put_styled_segments writes plain text into cells" do
    @screen.put_styled_segments([{text: "hi", fg: nil, bg: nil}])
    assert_equal "h", @screen.grid[0][0].char
    assert_equal "i", @screen.grid[0][1].char
  end

  test "put_styled_segments applies fg/bg/bold/italic/underline/inverse" do
    seg = {text: "X", fg: 1, bg: 2, bold: true, italic: true,
           underline: true, inverse: true}
    @screen.put_styled_segments([seg])
    cell = @screen.grid[0][0]
    assert_equal "X",  cell.char
    assert_equal 1,    cell.fg
    assert_equal 2,    cell.bg
    assert_equal true, cell.bold
    assert_equal true, cell.italic
    assert_equal true, cell.underline
    assert_equal true, cell.inverse
  end

  test "put_styled_segments translates [:rgb, r, g, b] to [r, g, b]" do
    @screen.put_styled_segments([{text: "X", fg: [:rgb, 10, 20, 30], bg: [:rgb, 40, 50, 60]}])
    cell = @screen.grid[0][0]
    assert_equal [10, 20, 30], cell.fg
    assert_equal [40, 50, 60], cell.bg
  end

  test "put_styled_segments restores prior @attrs after writing" do
    # Pre-load some SGR state via the parser path.
    parser = Echoes::Parser.new(@screen)
    parser.feed("\e[31m")  # red fg
    @screen.put_styled_segments([{text: "Y", fg: 4, bold: true}])
    parser.feed("Z")
    assert_equal 4, @screen.grid[0][0].fg
    assert_equal 1, @screen.grid[0][1].fg  # red restored — Z is red
    assert_equal false, @screen.grid[0][1].bold
  end

  test "put_styled_segments handles multiple segments with mixed attrs" do
    segs = [
      {text: "ab",  fg: 1, bold: true},
      {text: "cd",  fg: 2, bold: false},
    ]
    @screen.put_styled_segments(segs)
    assert_equal 1, @screen.grid[0][0].fg
    assert_equal true, @screen.grid[0][0].bold
    assert_equal 2, @screen.grid[0][2].fg
    assert_equal false, @screen.grid[0][2].bold
  end
end

class Echoes::ScreenHostileCountsTest < Test::Unit::TestCase
  HUGE = 999_999_999

  setup do
    @screen = Echoes::Screen.new(rows: 5, cols: 10)
    5.times { |r| 10.times { |c| @screen.cursor.row = r; @screen.cursor.col = c; @screen.put_char('x') } }
    @screen.cursor.row = 2
    @screen.cursor.col = 3
  end

  def assert_prompt
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0, :<, 0.5
  end

  def blank_rows
    @screen.grid.count { |row| row.all? { |cell| cell.char == ' ' } }
  end

  test "scroll_up with a huge count clears the region and returns promptly" do
    assert_prompt { @screen.scroll_up(HUGE) }
    assert_equal 5, blank_rows
  end

  test "scroll_down, insert_lines and delete_lines with huge counts return promptly" do
    assert_prompt { @screen.scroll_down(HUGE) }
    assert_equal 5, blank_rows
    @screen.put_char('y')
    assert_prompt { @screen.insert_lines(HUGE) }
    assert_prompt { @screen.delete_lines(HUGE) }
    assert_equal 5, blank_rows
  end

  test "insert_chars and delete_chars with huge counts clear the rest of the row only" do
    assert_prompt { @screen.delete_chars(HUGE) }
    assert_equal 'xxx       ', @screen.grid[2].map(&:char).join
    assert_equal 'xxxxxxxxxx', @screen.grid[1].map(&:char).join
    @screen.cursor.col = 0
    assert_prompt { @screen.insert_chars(HUGE) }
    assert_equal '          ', @screen.grid[2].map(&:char).join
  end

  test "repeat_char and backward_tab with huge counts return promptly" do
    @screen.put_char('z')
    assert_prompt { @screen.repeat_char(HUGE) }
    assert_prompt { @screen.backward_tab(HUGE) }
    assert_equal 0, @screen.cursor.col
  end

  test "a CSI parameter with hundreds of digits is handled promptly" do
    parser = Echoes::Parser.new(@screen)
    assert_prompt { parser.feed("\e[#{'9' * 500}S") }
    assert_equal 5, blank_rows
    # and the parser is back in ground state
    parser.feed("A")
    assert_equal 'A', @screen.grid[@screen.cursor.row][@screen.cursor.col - 1].char
  end
end

class Echoes::ScreenCombiningFloodTest < Test::Unit::TestCase
  test "a flood of combining marks is capped per cell and returns promptly" do
    screen = Echoes::Screen.new(rows: 5, cols: 10)
    screen.put_char('a')
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    50_000.times { screen.put_char("́") }
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0, :<, 0.5
    assert_operator screen.grid[0][0].char.length, :<=, Echoes::Screen::MAX_COMBINING_MARKS + 1
    assert_equal "á", screen.grid[0][0].char[0, 2]
  end
end

class Echoes::ScreenRestoreAfterResizeTest < Test::Unit::TestCase
  test "restoring a cursor saved before the window shrank clamps it to the grid" do
    screen = Echoes::Screen.new(rows: 50, cols: 80)
    parser = Echoes::Parser.new(screen)
    parser.feed("\e[45;70H\e[?1049h")   # vim-style: save cursor + alt screen
    screen.resize(24, 40)
    parser.feed("\e[?1049lx")            # back to main screen, then print
    assert_equal 23, screen.cursor.row
    assert_equal 'x', screen.grid[23][39].char
  end

  test "DECRC after a shrink clamps too" do
    screen = Echoes::Screen.new(rows: 10, cols: 10)
    screen.cursor.row = 9
    screen.cursor.col = 9
    screen.save_cursor
    screen.resize(5, 5)
    screen.restore_cursor
    screen.put_char('y')
    assert_equal 'y', screen.grid[4][4].char
  end
end

class Echoes::ScreenRisTest < Test::Unit::TestCase
  test "ESC c resets the modes a crashed TUI leaves behind" do
    screen = Echoes::Screen.new(rows: 5, cols: 10)
    disposed = []
    screen.placement_disposer = ->(p) { disposed << p }
    parser = Echoes::Parser.new(screen)
    parser.feed("\e]0;t\a\e[22;0t")                       # push a title
    parser.feed("\e[?1000h\e[?1006h\e[?2026h\e[?7l\e[?2004h\e[?1049h\e=")
    screen.placements << { image: {}, anchor_row: 0, anchor_col: 0, cell_rows: 1, cell_cols: 1 }
    assert screen.using_alt_screen?
    parser.feed("\ec")
    refute screen.using_alt_screen?
    assert_equal :off, screen.mouse_tracking
    assert_equal :default, screen.mouse_encoding
    refute screen.sync_active
    assert screen.auto_wrap?
    refute screen.bracketed_paste_mode?
    refute screen.application_keypad
    assert_empty screen.placements
    assert_equal 1, disposed.size
    assert_empty screen.instance_variable_get(:@title_stack)
    parser.feed("x")
    assert_equal 'x', screen.grid[0][0].char
  end
end

class Echoes::ScreenBoundedStacksTest < Test::Unit::TestCase
  test "the title stack keeps at most ten entries" do
    screen = Echoes::Screen.new(rows: 5, cols: 10)
    parser = Echoes::Parser.new(screen)
    30.times { |i| parser.feed("\e]0;t#{i}\a\e[22;0t") }
    assert_equal Echoes::Screen::TITLE_STACK_LIMIT, screen.instance_variable_get(:@title_stack).size
    parser.feed("\e[23;0t")
    assert_equal 't29', screen.title
  end

  test "command marks are capped" do
    screen = Echoes::Screen.new(rows: 5, cols: 10)
    (Echoes::Screen::COMMAND_MARKS_LIMIT + 100).times { screen.osc133_mark(:prompt_start) }
    assert_equal Echoes::Screen::COMMAND_MARKS_LIMIT, screen.command_marks.size
  end
end

class Echoes::ScreenPlacementAndShiftTest < Test::Unit::TestCase
  def image_screen
    screen = Echoes::Screen.new(rows: 10, cols: 20)
    screen.cell_pixel_width = 8.0
    screen.cell_pixel_height = 16.0
    screen
  end

  test "re-placing an image at the same anchor replaces the earlier placement" do
    screen = image_screen
    disposed = 0
    screen.placement_disposer = ->(_p) { disposed += 1 }
    img = {rgba: 'x' * (16 * 16 * 4), width: 16, height: 16}
    3.times { screen.put_kitty_image(image: img, image_id: '1', suppress_cursor: true) }
    assert_equal 1, screen.placements.size
    assert_equal 2, disposed
    # a different id at the same spot is a separate placement
    screen.put_kitty_image(image: img, image_id: '2', suppress_cursor: true)
    assert_equal 2, screen.placements.size
  end

  test "dropping the oldest scrollback line notifies the shift handler" do
    screen = Echoes::Screen.new(rows: 3, cols: 5)
    shifts = []
    screen.scrollback_shift_handler = ->(d) { shifts << d }
    limit = Echoes::Screen.scrollback_limit
    # 3 rows: the first two feeds don't scroll; scrollback fills after
    # `limit` scrolls, and each of the next three drops a line.
    (limit + 2 + 3).times { screen.line_feed }
    assert_equal [-1, -1, -1], shifts
  end

  test "row_wrapped? reports soft wraps in scrollback and grid" do
    screen = Echoes::Screen.new(rows: 2, cols: 4)
    "abcdefgh".each_char { |c| screen.put_char(c) }   # wraps once, then pending
    screen.put_char('i')                               # wraps again
    # rows: "abcd"(wrapped) "efgh"(wrapped) "i"  → first row in scrollback
    assert screen.row_wrapped?(0)
    assert screen.row_wrapped?(1)
    refute screen.row_wrapped?(2)
  end
end

class Echoes::ScreenKeyboardFlagsTest < Test::Unit::TestCase
  setup do
    @screen = Echoes::Screen.new(rows: 5, cols: 10)
  end

  test "no flags until a program asks" do
    assert_equal 0, @screen.keyboard_flags
  end

  test "push and pop keep a stack" do
    @screen.push_keyboard_flags(1)
    @screen.push_keyboard_flags(15)
    assert_equal 15, @screen.keyboard_flags
    @screen.pop_keyboard_flags
    assert_equal 1, @screen.keyboard_flags
    @screen.pop_keyboard_flags
    assert_equal 0, @screen.keyboard_flags
  end

  test "popping past the bottom leaves no flags" do
    @screen.push_keyboard_flags(1)
    @screen.pop_keyboard_flags(5)
    assert_equal 0, @screen.keyboard_flags
    @screen.pop_keyboard_flags
    assert_equal 0, @screen.keyboard_flags
  end

  test "unknown flag bits are ignored" do
    @screen.push_keyboard_flags(0b1100000 | 1)
    assert_equal 1, @screen.keyboard_flags
  end

  test "the stack is capped and evicts the oldest entry" do
    (1..Echoes::Screen::KEYBOARD_STACK_LIMIT + 2).each { |i| @screen.push_keyboard_flags(i & 31) }
    assert_equal (Echoes::Screen::KEYBOARD_STACK_LIMIT + 2) & 31, @screen.keyboard_flags
    Echoes::Screen::KEYBOARD_STACK_LIMIT.times { @screen.pop_keyboard_flags }
    assert_equal 0, @screen.keyboard_flags, "oldest entries should have been evicted"
  end

  test "set replaces the current flags in mode 1" do
    @screen.push_keyboard_flags(3)
    @screen.set_keyboard_flags(8, 1)
    assert_equal 8, @screen.keyboard_flags
    @screen.pop_keyboard_flags
    assert_equal 0, @screen.keyboard_flags
  end

  test "set on an empty stack behaves like a push so pop undoes it" do
    @screen.set_keyboard_flags(1)
    assert_equal 1, @screen.keyboard_flags
    @screen.pop_keyboard_flags
    assert_equal 0, @screen.keyboard_flags
  end

  test "set mode 2 ors bits in and mode 3 clears them" do
    @screen.push_keyboard_flags(1)
    @screen.set_keyboard_flags(8, 2)
    assert_equal 9, @screen.keyboard_flags
    @screen.set_keyboard_flags(1, 3)
    assert_equal 8, @screen.keyboard_flags
  end

  test "the alternate screen has its own stack, dropped on exit" do
    @screen.push_keyboard_flags(1)
    @screen.switch_to_alt_screen
    assert_equal 0, @screen.keyboard_flags
    @screen.push_keyboard_flags(31)
    assert_equal 31, @screen.keyboard_flags
    @screen.switch_to_main_screen
    assert_equal 1, @screen.keyboard_flags
    @screen.switch_to_alt_screen
    assert_equal 0, @screen.keyboard_flags, "a crashed TUI's flags must not leak into the next one"
  end

  test "RIS clears both stacks" do
    @screen.push_keyboard_flags(1)
    @screen.switch_to_alt_screen
    @screen.push_keyboard_flags(2)
    @screen.reset
    assert_equal 0, @screen.keyboard_flags
    @screen.switch_to_alt_screen
    assert_equal 0, @screen.keyboard_flags
  end
end

class Echoes::ScreenModifyOtherKeysTest < Test::Unit::TestCase
  test "modifyOtherKeys is off until a program turns it on, and RIS turns it off" do
    screen = Echoes::Screen.new(rows: 5, cols: 10)
    assert_equal 0, screen.modify_other_keys
    screen.modify_other_keys = 2
    assert_equal 2, screen.modify_other_keys
    screen.reset
    assert_equal 0, screen.modify_other_keys
  end
end
