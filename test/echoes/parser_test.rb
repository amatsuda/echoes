# frozen_string_literal: true

require "test_helper"

class Echoes::ParserTest < Test::Unit::TestCase
  setup do
    @screen = Echoes::Screen.new(rows: 5, cols: 10)
    @parser = Echoes::Parser.new(@screen)
  end

  def row_text(r)
    @screen.grid[r].map(&:char).join.rstrip
  end

  test "printable text" do
    @parser.feed("Hello")
    assert_equal("Hello", row_text(0))
    assert_equal(0, @screen.cursor.row)
    assert_equal(5, @screen.cursor.col)
  end

  test "CR LF" do
    @parser.feed("AB\r\nCD")
    assert_equal("AB", row_text(0))
    assert_equal("CD", row_text(1))
  end

  test "cursor position CSI H" do
    @parser.feed("\e[3;5H")
    assert_equal(2, @screen.cursor.row)
    assert_equal(4, @screen.cursor.col)
  end

  test "cursor position default CSI H" do
    @parser.feed("\e[H")
    assert_equal(0, @screen.cursor.row)
    assert_equal(0, @screen.cursor.col)
  end

  test "cursor movement A B C D" do
    @parser.feed("\e[3;5H")
    @parser.feed("\e[1A")
    assert_equal(1, @screen.cursor.row)
    @parser.feed("\e[2B")
    assert_equal(3, @screen.cursor.row)
    @parser.feed("\e[3C")
    assert_equal(7, @screen.cursor.col)
    @parser.feed("\e[2D")
    assert_equal(5, @screen.cursor.col)
  end

  test "erase display CSI 2J" do
    @parser.feed("XXXXX")
    @parser.feed("\e[2J")
    assert_equal("", row_text(0))
  end

  test "erase line CSI K" do
    @parser.feed("ABCDE")
    @parser.feed("\e[1;3H") # cursor at row 0, col 2
    @parser.feed("\e[K")    # erase to right
    assert_equal("AB", row_text(0))
  end

  test "SGR bold and color" do
    @parser.feed("\e[1;31mX\e[0m")
    cell = @screen.grid[0][0]
    assert_equal("X", cell.char)
    assert_equal(true, cell.bold)
    assert_equal(1, cell.fg)
  end

  test "SGR reset" do
    @parser.feed("\e[1;31mA\e[0mB")
    a = @screen.grid[0][0]
    b = @screen.grid[0][1]
    assert_equal(true, a.bold)
    assert_equal(false, b.bold)
    assert_nil(b.fg)
  end

  test "hide and show cursor" do
    @parser.feed("\e[?25l")
    assert_equal(false, @screen.cursor.visible)
    @parser.feed("\e[?25h")
    assert_equal(true, @screen.cursor.visible)
  end

  test "save and restore cursor ESC 7/8" do
    @parser.feed("\e[3;5H")
    @parser.feed("\e7")
    @parser.feed("\e[1;1H")
    @parser.feed("\e8")
    assert_equal(2, @screen.cursor.row)
    assert_equal(4, @screen.cursor.col)
  end

  test "save and restore cursor CSI s/u" do
    @parser.feed("\e[3;5H")
    @parser.feed("\e[s")
    @parser.feed("\e[1;1H")
    @parser.feed("\e[u")
    assert_equal(2, @screen.cursor.row)
    assert_equal(4, @screen.cursor.col)
  end

  test "full reset ESC c" do
    @parser.feed("XXXXX")
    @parser.feed("\ec")
    assert_equal("", row_text(0))
    assert_equal(0, @screen.cursor.row)
    assert_equal(0, @screen.cursor.col)
  end

  test "scroll up CSI S" do
    @parser.feed("AAAAA\r\nBBBBB")
    @parser.feed("\e[1S")
    assert_equal("BBBBB", row_text(0))
  end

  test "scroll down CSI T" do
    @parser.feed("AAAAA\r\nBBBBB")
    @parser.feed("\e[1T")
    assert_equal("", row_text(0))
    assert_equal("AAAAA", row_text(1))
  end

  test "incomplete sequence then complete" do
    @parser.feed("\e[")
    @parser.feed("2J")
    # Should still work as a complete CSI 2J
    @parser.feed("Hello")
    assert_equal("Hello", row_text(0))
  end

  test "line feed scrolls at bottom" do
    4.times { @parser.feed("\n") }
    # Now at row 4 (last row)
    @parser.feed("Z")
    @parser.feed("\n")
    # Should have scrolled
    assert_equal(4, @screen.cursor.row)
  end

  test "CHA cursor horizontal absolute" do
    @parser.feed("ABCDE")
    @parser.feed("\e[3G")
    assert_equal(2, @screen.cursor.col)
  end

  test "VPA vertical position absolute" do
    @parser.feed("\e[4d")
    assert_equal(3, @screen.cursor.row)
  end

  test "insert lines CSI L" do
    @parser.feed("AAAAA\r\nBBBBB")
    @parser.feed("\e[1;1H")
    @parser.feed("\e[1L")
    assert_equal("", row_text(0))
    assert_equal("AAAAA", row_text(1))
  end

  test "delete lines CSI M" do
    @parser.feed("AAAAA\r\nBBBBB\r\nCCCCC")
    @parser.feed("\e[1;1H")
    @parser.feed("\e[1M")
    assert_equal("BBBBB", row_text(0))
    assert_equal("CCCCC", row_text(1))
  end

  test "UTF-8 multibyte character" do
    @parser.feed("café")
    assert_equal("café", row_text(0))
  end

  test "OSC sequence is consumed and ignored" do
    @parser.feed("\e]0;title\x07")
    @parser.feed("OK")
    assert_equal("OK", row_text(0))
  end

  test "reverse index ESC M" do
    @parser.feed("\eM")
    assert_equal(0, @screen.cursor.row)
  end

  test "set scroll region CSI r" do
    @parser.feed("\e[2;4r")
    # Cursor should reset to 0,0 after setting scroll region
    assert_equal(0, @screen.cursor.row)
    assert_equal(0, @screen.cursor.col)
  end

  test "OSC 66 multicell with scale" do
    @parser.feed("\e]66;s=2;A\x07")
    cell = @screen.grid[0][0]
    assert_equal("A", cell.char)
    assert_equal({cols: 2, rows: 2, scale: 2, frac_n: 0, frac_d: 0, valign: 0, halign: 0, family: nil, flip_h: false, flip_v: false}, cell.multicell)
    # Continuation cells
    assert_equal(:cont, @screen.grid[0][1].multicell)
    assert_equal(:cont, @screen.grid[1][0].multicell)
    assert_equal(:cont, @screen.grid[1][1].multicell)
    # Cursor advanced by 2 cols
    assert_equal(2, @screen.cursor.col)
  end

  test "OSC 66 multicell with explicit width" do
    @parser.feed("\e]66;s=2:w=3;Hi\x07")
    cell = @screen.grid[0][0]
    assert_equal("Hi", cell.char)
    assert_equal(6, cell.multicell[:cols])  # s*w = 2*3 = 6
    assert_equal(2, cell.multicell[:rows])
    assert_equal(6, @screen.cursor.col)
  end

  test "OSC 66 with ESC ST terminator" do
    @parser.feed("\e]66;s=2;B\e\\")
    cell = @screen.grid[0][0]
    assert_equal("B", cell.char)
    assert_equal(2, cell.multicell[:scale])
  end

  test "OSC 66 with alignment" do
    @parser.feed("\e]66;s=2:v=2:h=1;X\x07")
    mc = @screen.grid[0][0].multicell
    assert_equal(2, mc[:valign])
    assert_equal(1, mc[:halign])
  end

  test "OSC 66 valign accepts v=3 (Echoes baseline-align mode)" do
    @parser.feed("\e]66;s=2:v=3;X\x07")
    mc = @screen.grid[0][0].multicell
    assert_equal(3, mc[:valign],
                 "v=3 should land in the multicell hash so gui.rb's draw_y can hit the baseline branch")
  end

  test "OSC 66 valign clamps out-of-range values to 3" do
    @parser.feed("\e]66;s=2:v=9;X\x07")
    mc = @screen.grid[0][0].multicell
    assert_equal(3, mc[:valign], "valign higher than 3 should clamp to 3 (new upper bound)")
  end

  test "OSC 66 multicell with multibyte UTF-8 text" do
    @parser.feed("\e]66;s=2;\u{3042}\x07")  # あ
    cell = @screen.grid[0][0]
    assert_equal("\u{3042}", cell.char)
    assert_equal(2, cell.multicell[:scale])
  end

  test "OSC 66 multicell with multiple CJK characters" do
    @parser.feed("\e]66;s=2:w=3;\u{3042}\u{3044}\x07")  # あい
    cell = @screen.grid[0][0]
    assert_equal("\u{3042}\u{3044}", cell.char)
  end

  test "OSC 66 with fractional scaling" do
    @parser.feed("\e]66;s=2:n=1:d=4;Y\x07")
    mc = @screen.grid[0][0].multicell
    assert_equal(1, mc[:frac_n])
    assert_equal(4, mc[:frac_d])
  end

  test "OSC 66 ignores f= (Echoes extension lives on OSC 7772 ;multicell)" do
    @parser.feed("\e]66;s=2:f=Helvetica Neue;Title\x07")
    mc = @screen.grid[0][0].multicell
    assert_nil(mc[:family], "OSC 66 must stay strictly kitty-compatible")
    assert_equal(2, mc[:scale])
  end

  test "OSC 66 ignores flip= (Echoes extension lives on OSC 7772 ;multicell)" do
    @parser.feed("\e]66;s=2:flip=hv;X\x07")
    mc = @screen.grid[0][0].multicell
    assert_equal false, mc[:flip_h]
    assert_equal false, mc[:flip_v]
  end

  test "OSC 7772 ;multicell with f=family records the family" do
    @parser.feed("\e]7772;multicell;s=2:f=Helvetica Neue;Title\x07")
    mc = @screen.grid[0][0].multicell
    assert_equal("Helvetica Neue", mc[:family])
    assert_equal(2, mc[:scale])
  end

  test "OSC 7772 ;multicell f= empty value leaves family nil" do
    @parser.feed("\e]7772;multicell;s=2:f=;X\x07")
    mc = @screen.grid[0][0].multicell
    assert_nil(mc[:family])
  end

  test "OSC 7772 ;multicell reserves the measured width, or the cell grid with grid=1" do
    # 12px per character on 8px cells: "Hi" measures ceil(24 / 8) = 3
    # cells; its cell-grid count at scale 2 is 4.
    @screen.cell_pixel_width = 8.0
    @screen.glyph_measurer = ->(text, _family, _scale, _frac_n, _frac_d, _bold) { text.length * 12.0 }

    @parser.feed("\e]7772;multicell;s=2:f=Noto Serif;Hi\x07")
    assert_equal(3, @screen.grid[0][0].multicell[:cols])

    @parser.feed("\e]7772;multicell;s=2:f=Noto Serif:grid=1;Hi\x07")
    assert_equal(4, @screen.grid[0][3].multicell[:cols])
  end

  test "OSC 7772 ;multicell flip=h sets flip_h" do
    @parser.feed("\e]7772;multicell;s=2:flip=h;\u{1F407}\x07")
    mc = @screen.grid[0][0].multicell
    assert_equal true,  mc[:flip_h]
    assert_equal false, mc[:flip_v]
  end

  test "OSC 7772 ;multicell flip=v sets flip_v" do
    @parser.feed("\e]7772;multicell;s=2:flip=v;X\x07")
    mc = @screen.grid[0][0].multicell
    assert_equal false, mc[:flip_h]
    assert_equal true,  mc[:flip_v]
  end

  test "OSC 7772 ;multicell flip=hv (or vh) sets both axes" do
    @parser.feed("\e]7772;multicell;s=2:flip=hv;X\x07")
    mc = @screen.grid[0][0].multicell
    assert_equal true, mc[:flip_h]
    assert_equal true, mc[:flip_v]

    @parser.feed("\e[H\e]7772;multicell;s=2:flip=vh;Y\x07")
    mc = @screen.grid[0][0].multicell
    assert_equal true, mc[:flip_h]
    assert_equal true, mc[:flip_v]
  end

  test "OSC 7772 ;multicell accepts the standard kitty knobs (s, w, v, h)" do
    @parser.feed("\e]7772;multicell;s=2:w=3;Hi\x07")
    mc = @screen.grid[0][0].multicell
    assert_equal 2, mc[:scale]
    assert_equal 6, mc[:cols]   # scale * width
  end

  test "DCS sixel sequence creates multicell with sixel data" do
    # ESC P q [sixel] ESC \
    # '~' = all 6 bits set, 1 pixel wide, 6 pixels tall
    @screen.cell_pixel_width = 8.0
    @screen.cell_pixel_height = 8.0
    @parser.feed("\ePq~\e\\")
    cell = @screen.grid[0][0]
    assert_not_nil(cell.multicell)
    assert_true(cell.multicell.is_a?(Hash))
    assert_not_nil(cell.multicell[:sixel])
    assert_equal(1, cell.multicell[:sixel][:width])
    assert_equal(6, cell.multicell[:sixel][:height])
  end

  test "DCS sixel with params" do
    @screen.cell_pixel_width = 8.0
    @screen.cell_pixel_height = 8.0
    @parser.feed("\eP0;1q~\e\\")
    cell = @screen.grid[0][0]
    assert_not_nil(cell.multicell)
    assert_not_nil(cell.multicell[:sixel])
  end

  test "DCS sixel positions cursor after image" do
    @screen.cell_pixel_width = 8.0
    @screen.cell_pixel_height = 8.0
    @parser.feed("\ePq!16~\e\\")
    # 16px wide / 8px cell = 2 cols; 6px tall / 8px cell = 1 row
    # Cursor should be at beginning of next row after image
    assert_equal(0, @screen.cursor.col)
  end

  test "cursor next line CSI E" do
    @parser.feed("\e[3;5H")  # row 2, col 4
    @parser.feed("\e[2E")
    assert_equal(4, @screen.cursor.row)
    assert_equal(0, @screen.cursor.col)
  end

  test "cursor prev line CSI F" do
    @parser.feed("\e[4;5H")  # row 3, col 4
    @parser.feed("\e[2F")
    assert_equal(1, @screen.cursor.row)
    assert_equal(0, @screen.cursor.col)
  end

  test "SGR italic" do
    @parser.feed("\e[3mX\e[23mY")
    assert_true(@screen.grid[0][0].italic)
    assert_false(@screen.grid[0][1].italic)
  end

  test "SGR faint" do
    @parser.feed("\e[2mX\e[22mY")
    assert_true(@screen.grid[0][0].faint)
    assert_false(@screen.grid[0][1].faint)
  end

  test "SGR strikethrough" do
    @parser.feed("\e[9mX\e[29mY")
    assert_true(@screen.grid[0][0].strikethrough)
    assert_false(@screen.grid[0][1].strikethrough)
  end

  test "SGR 22 resets both bold and faint" do
    @parser.feed("\e[1;2mX\e[22mY")
    x = @screen.grid[0][0]
    y = @screen.grid[0][1]
    assert_true(x.bold)
    assert_true(x.faint)
    assert_false(y.bold)
    assert_false(y.faint)
  end

  test "insert mode CSI 4h pushes chars right" do
    @parser.feed("ABCDE")
    @parser.feed("\e[1;3H")  # cursor at col 2
    @parser.feed("\e[4h")     # enable insert mode
    @parser.feed("XY")
    assert_equal("ABXYCDE", row_text(0))
  end

  test "insert mode CSI 4l disables" do
    @parser.feed("\e[4h")
    @parser.feed("\e[4l")
    @parser.feed("ABCDE")
    @parser.feed("\e[1;3H")
    @parser.feed("X")
    assert_equal("ABXDE", row_text(0))  # overwrites, not inserts
  end

  test "origin mode ?6h makes CUP relative to scroll region" do
    @parser.feed("\e[2;4r")   # scroll region rows 2-4 (1-indexed)
    @parser.feed("\e[?6h")    # enable origin mode, cursor goes to scroll top
    assert_equal(1, @screen.cursor.row)  # scroll_top = row 1
    @parser.feed("\e[2;1H")   # CUP row 2 in origin = absolute row 2
    assert_equal(2, @screen.cursor.row)
  end

  test "origin mode ?6h clamps cursor to scroll region" do
    @parser.feed("\e[2;4r")
    @parser.feed("\e[?6h")
    @parser.feed("\e[10;1H")  # row 10 exceeds scroll region
    assert_equal(3, @screen.cursor.row)  # clamped to scroll_bottom
  end

  test "origin mode ?6l disables" do
    @parser.feed("\e[2;4r")
    @parser.feed("\e[?6h")
    @parser.feed("\e[?6l")
    assert_false(@screen.origin_mode?)
    @parser.feed("\e[1;1H")
    assert_equal(0, @screen.cursor.row)  # absolute again
  end

  test "mouse tracking ?1000h enables normal mode" do
    @parser.feed("\e[?1000h")
    assert_equal(:normal, @screen.mouse_tracking)
  end

  test "mouse tracking ?1000l disables" do
    @parser.feed("\e[?1000h")
    @parser.feed("\e[?1000l")
    assert_equal(:off, @screen.mouse_tracking)
  end

  test "mouse SGR encoding ?1006h enables" do
    @parser.feed("\e[?1006h")
    assert_equal(:sgr, @screen.mouse_encoding)
  end

  test "mouse tracking modes" do
    @parser.feed("\e[?9h")
    assert_equal(:x10, @screen.mouse_tracking)
    @parser.feed("\e[?1002h")
    assert_equal(:button_event, @screen.mouse_tracking)
    @parser.feed("\e[?1003h")
    assert_equal(:any_event, @screen.mouse_tracking)
  end

  test "auto-wrap disabled prevents line wrap" do
    @parser.feed("\e[?7l")
    @parser.feed("ABCDEFGHIJKLM")  # 13 chars on 10-col screen
    assert_equal(0, @screen.cursor.row)  # stayed on row 0
    assert_equal(9, @screen.cursor.col)  # clamped to last col
    assert_equal("ABCDEFGHIM", row_text(0))  # last char overwrites at col 9
  end

  test "auto-wrap re-enabled resumes wrapping" do
    @parser.feed("\e[?7l")
    @parser.feed("\e[?7h")
    @parser.feed("ABCDEFGHIJK")  # 11 chars wraps on 10-col screen
    assert_equal(1, @screen.cursor.row)
    assert_equal("K", row_text(1))
  end

  test "insert characters CSI @" do
    @parser.feed("ABCDE")
    @parser.feed("\e[1;3H")  # cursor at col 2
    @parser.feed("\e[2@")     # insert 2 blanks
    assert_equal("AB  CDE", row_text(0))
    assert_equal(2, @screen.cursor.col)  # cursor doesn't move
  end

  test "erase characters CSI X" do
    @parser.feed("ABCDE")
    @parser.feed("\e[1;2H")  # cursor at col 1
    @parser.feed("\e[3X")     # erase 3 chars
    assert_equal("A   E", row_text(0))
    assert_equal(1, @screen.cursor.col)  # cursor doesn't move
  end

  test "OSC 0 sets screen title" do
    @parser.feed("\e]0;my title\x07")
    assert_equal("my title", @screen.title)
  end

  test "OSC 2 sets screen title" do
    @parser.feed("\e]2;window title\x07")
    assert_equal("window title", @screen.title)
  end

  test "OSC 0 with ESC ST terminator" do
    @parser.feed("\e]0;test title\e\\")
    assert_equal("test title", @screen.title)
  end

  test "SGR 24-bit true color foreground" do
    @parser.feed("\e[38;2;255;128;0mX")
    cell = @screen.grid[0][0]
    assert_equal([255, 128, 0], cell.fg)
  end

  test "SGR 24-bit true color background" do
    @parser.feed("\e[48;2;0;128;255mX")
    cell = @screen.grid[0][0]
    assert_equal([0, 128, 255], cell.bg)
  end

  test "SGR 24-bit true color fg and bg combined" do
    @parser.feed("\e[38;2;255;0;0;48;2;0;0;255mX")
    cell = @screen.grid[0][0]
    assert_equal([255, 0, 0], cell.fg)
    assert_equal([0, 0, 255], cell.bg)
  end

  test "SGR 24-bit true color reset by SGR 0" do
    @parser.feed("\e[38;2;255;0;0mA\e[0mB")
    a = @screen.grid[0][0]
    b = @screen.grid[0][1]
    assert_equal([255, 0, 0], a.fg)
    assert_nil(b.fg)
  end

  test "DA1 CSI c responds with device attributes" do
    responses = []
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\e[c")
    assert_equal(["\e[?62;22c"], responses)
  end

  test "DA1 CSI 0c responds with device attributes" do
    responses = []
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\e[0c")
    assert_equal(["\e[?62;22c"], responses)
  end

  test "DSR CSI 6n responds with cursor position report" do
    responses = []
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\e[3;5H")  # cursor at row 2, col 4
    parser.feed("\e[6n")
    assert_equal(["\e[3;5R"], responses)
  end

  test "DSR CSI 5n responds with device OK" do
    responses = []
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\e[5n")
    assert_equal(["\e[0n"], responses)
  end

  test "DSR CSI 6n without writer does not crash" do
    @parser.feed("\e[6n")  # default parser has no writer
    # Should not raise
  end

  test "DA2 CSI > c responds with secondary device attributes" do
    responses = []
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\e[>c")
    assert_equal(["\e[>1;100;0c"], responses)
  end

  test "DA2 CSI > 0c responds with secondary device attributes" do
    responses = []
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\e[>0c")
    assert_equal(["\e[>1;100;0c"], responses)
  end

  test "DA2 CSI > c does not trigger DA1 response" do
    responses = []
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\e[>c")
    assert_not_include(responses, "\e[?62;22c")
  end

  test "DA3 CSI = c does not trigger DA1 response" do
    responses = []
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\e[=c")
    assert_equal([], responses)
  end

  test "OSC with ESC ST does not print backslash" do
    @parser.feed("\e]0;title\e\\")
    assert_equal("title", @screen.title)
    assert_equal("", row_text(0))  # no backslash printed
  end

  test "CAN aborts CSI sequence" do
    @parser.feed("\e[1")      # start CSI
    @parser.feed("\x18")      # CAN - abort
    @parser.feed("Hello")     # should be printed normally
    assert_equal("Hello", row_text(0))
  end

  test "C0 controls execute during CSI sequence" do
    @parser.feed("ABC")
    @parser.feed("\e[")       # start CSI
    @parser.feed("\r")        # CR should execute
    @parser.feed("H")        # final byte for CSI H (cursor home)
    assert_equal(0, @screen.cursor.col)  # CR executed during CSI
  end

  test "focus reporting ?1004h enables" do
    @parser.feed("\e[?1004h")
    assert_true(@screen.focus_reporting?)
  end

  test "focus reporting ?1004l disables" do
    @parser.feed("\e[?1004h")
    @parser.feed("\e[?1004l")
    assert_false(@screen.focus_reporting?)
  end

  test "bracketed paste mode ?2004h enables" do
    @parser.feed("\e[?2004h")
    assert_true(@screen.bracketed_paste_mode?)
  end

  test "bracketed paste mode ?2004l disables" do
    @parser.feed("\e[?2004h")
    @parser.feed("\e[?2004l")
    assert_false(@screen.bracketed_paste_mode?)
  end

  test "synchronized output mode ?2026h enables sync_active" do
    refute @screen.sync_active
    @parser.feed("\e[?2026h")
    assert @screen.sync_active
  end

  test "synchronized output mode ?2026l disables sync_active" do
    @parser.feed("\e[?2026h")
    @parser.feed("\e[?2026l")
    refute @screen.sync_active
  end

  test "DECCKM ?1h enables application cursor keys" do
    @parser.feed("\e[?1h")
    assert_true(@screen.application_cursor_keys?)
  end

  test "DECCKM ?1l disables application cursor keys" do
    @parser.feed("\e[?1h")
    @parser.feed("\e[?1l")
    assert_false(@screen.application_cursor_keys?)
  end

  test "alt screen ?1049h switches to alt screen and saves cursor" do
    @parser.feed("Hello")
    @parser.feed("\e[2;4H")  # cursor at row 1, col 3
    @parser.feed("\e[?1049h")
    assert_true(@screen.using_alt_screen?)
    assert_equal(0, @screen.cursor.row)
    assert_equal(0, @screen.cursor.col)
    assert_equal("", row_text(0))  # alt screen is blank
  end

  test "alt screen ?1049l restores main screen and cursor" do
    @parser.feed("Hello")
    @parser.feed("\e[2;4H")  # cursor at row 1, col 3
    @parser.feed("\e[?1049h")
    @parser.feed("Alt")
    @parser.feed("\e[?1049l")
    assert_false(@screen.using_alt_screen?)
    assert_equal(1, @screen.cursor.row)
    assert_equal(3, @screen.cursor.col)
    assert_equal("Hello", row_text(0))  # main screen restored
  end

  test "alt screen ?47h/?47l without cursor save/restore" do
    @parser.feed("Main")
    @parser.feed("\e[2;5H")  # cursor at row 1, col 4
    @parser.feed("\e[?47h")
    assert_true(@screen.using_alt_screen?)
    assert_equal("", row_text(0))
    @parser.feed("Alt")
    @parser.feed("\e[?47l")
    assert_false(@screen.using_alt_screen?)
    assert_equal("Main", row_text(0))
  end

  test "alt screen ignores double switch" do
    @parser.feed("Hello")
    @parser.feed("\e[?1049h")
    @parser.feed("Alt1")
    @parser.feed("\e[?1049h")  # second switch should be no-op
    assert_equal("Alt1", row_text(0))  # alt screen preserved
    @parser.feed("\e[?1049l")
    assert_equal("Hello", row_text(0))  # main restored
  end

  test "alt screen has no scrollback" do
    5.times { |i| @parser.feed("Line#{i}\r\n") }
    assert_true(@screen.scrollback.size > 0)
    @parser.feed("\e[?1049h")
    assert_equal(0, @screen.scrollback.size)
    @parser.feed("\e[?1049l")
    assert_true(@screen.scrollback.size > 0)  # main scrollback restored
  end

  test "soft reset CSI ! p resets modes but preserves screen" do
    @parser.feed("Hello")
    @parser.feed("\e[?1h")   # DECCKM on
    @parser.feed("\e[?7l")   # auto-wrap off
    @parser.feed("\e[4h")    # insert mode on
    @parser.feed("\e[?25l")  # hide cursor
    @parser.feed("\e[2;4r")  # scroll region
    @parser.feed("\e[!p")    # soft reset
    assert_false(@screen.application_cursor_keys?)
    assert_true(@screen.auto_wrap?)
    assert_false(@screen.insert_mode)
    assert_true(@screen.cursor.visible)
    assert_equal("Hello", row_text(0))  # screen content preserved
  end

  test "soft reset preserves cursor position" do
    @parser.feed("\e[3;5H")
    @parser.feed("\e[!p")
    assert_equal(2, @screen.cursor.row)
    assert_equal(4, @screen.cursor.col)
  end

  test "DECSC/DECRC saves and restores full terminal state" do
    @parser.feed("\e[1;31m")     # bold + red fg
    @parser.feed("\e(0")          # DEC Special Graphics G0
    @parser.feed("\e[?7l")        # auto-wrap off
    @parser.feed("\e[3;5H")       # cursor at row 2, col 4
    @parser.feed("\e7")           # DECSC
    @parser.feed("\e[0m")         # reset SGR
    @parser.feed("\e(B")          # back to ASCII
    @parser.feed("\e[?7h")        # auto-wrap on
    @parser.feed("\e[1;1H")       # move cursor
    @parser.feed("\e8")           # DECRC
    assert_equal(2, @screen.cursor.row)
    assert_equal(4, @screen.cursor.col)
    assert_false(@screen.auto_wrap?)
    # SGR attrs restored: next char should be bold red
    @parser.feed("X")
    cell = @screen.grid[2][4]
    assert_true(cell.bold)
    assert_equal(1, cell.fg)
  end

  test "SGR 5 blink" do
    @parser.feed("\e[5mX\e[25mY")
    assert_true(@screen.grid[0][0].blink)
    assert_false(@screen.grid[0][1].blink)
  end

  test "SGR 8 concealed" do
    @parser.feed("\e[8mX\e[28mY")
    assert_true(@screen.grid[0][0].concealed)
    assert_false(@screen.grid[0][1].concealed)
  end

  test "OSC 52 set clipboard calls handler" do
    clipboard = nil
    @screen.clipboard_handler = ->(action, text) {
      clipboard = text if action == :set
    }
    parser = Echoes::Parser.new(@screen)
    # "Hello" in Base64 = "SGVsbG8="
    parser.feed("\e]52;c;SGVsbG8=\x07")
    assert_equal("Hello", clipboard)
  end

  test "OSC 52 query replies with what the clipboard handler hands back" do
    responses = []
    @screen.clipboard_handler = ->(action, _text) { 'secret' if action == :get }
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\e]52;c;?\x07")
    assert_equal(["\e]52;c;#{['secret'].pack('m0')}\e\\"], responses)
  end

  test "OSC 52 query still answers (with nothing) when the handler refuses the read" do
    responses = []
    @screen.clipboard_handler = ->(action, _text) { '' if action == :get }
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\e]52;c;?\x07")
    assert_equal(["\e]52;c;\e\\"], responses)
  end

  test "BEL sets bell flag on screen" do
    @parser.feed("\x07")
    assert_true(@screen.bell)
  end

  test "OSC 8 hyperlink sets cell hyperlink" do
    @parser.feed("\e]8;;https://example.com\x07")
    @parser.feed("click")
    @parser.feed("\e]8;;\x07")
    assert_equal("https://example.com", @screen.grid[0][0].hyperlink)
    assert_equal("https://example.com", @screen.grid[0][4].hyperlink)
    assert_nil(@screen.grid[0][5].hyperlink)  # after closing OSC 8
  end

  test "OSC 8 hyperlink close clears" do
    @parser.feed("\e]8;;https://a.com\x07A\e]8;;\x07B")
    assert_equal("https://a.com", @screen.grid[0][0].hyperlink)
    assert_nil(@screen.grid[0][1].hyperlink)
  end

  test "DECSCUSR CSI 2 SP q sets steady block cursor" do
    @parser.feed("\e[2 q")
    assert_equal(2, @screen.cursor_style)
  end

  test "DECSCUSR CSI 5 SP q sets blinking bar cursor" do
    @parser.feed("\e[5 q")
    assert_equal(5, @screen.cursor_style)
  end

  test "DECSCUSR CSI 0 SP q resets to default" do
    @parser.feed("\e[5 q")
    @parser.feed("\e[0 q")
    assert_equal(0, @screen.cursor_style)
  end

  test "NEL ESC E moves to beginning of next line" do
    @parser.feed("\e[1;5H")  # cursor at row 0, col 4
    @parser.feed("\eE")
    assert_equal(1, @screen.cursor.row)
    assert_equal(0, @screen.cursor.col)
  end

  test "application keypad mode ESC = enables" do
    @parser.feed("\e=")
    assert_true(@screen.application_keypad)
  end

  test "normal keypad mode ESC > disables" do
    @parser.feed("\e=")
    @parser.feed("\e>")
    assert_false(@screen.application_keypad)
  end

  test "HTS ESC H sets tab stop at current column" do
    @parser.feed("\e[1;5H")  # cursor at col 4
    @parser.feed("\eH")       # set tab stop
    @parser.feed("\e[1;1H")  # cursor at col 0
    @parser.feed("\t")        # should tab to col 4
    assert_equal(4, @screen.cursor.col)
  end

  test "TBC CSI 0g clears tab stop at current column" do
    @parser.feed("\e[1;9H")  # cursor at col 8 (default tab stop)
    @parser.feed("\e[0g")     # clear tab stop at col 8
    @parser.feed("\e[1;1H")  # back to col 0
    @parser.feed("\t")        # should skip to col 16 (next default stop) or 9 (col limit)
    assert_not_equal(8, @screen.cursor.col)
  end

  test "TBC CSI 3g clears all tab stops" do
    @parser.feed("\e[3g")     # clear all tab stops
    @parser.feed("\t")        # no stops, go to end of line
    assert_equal(9, @screen.cursor.col)  # last col (10-col screen)
  end

  test "ESC ( 0 activates DEC Special Graphics for G0" do
    @parser.feed("\e(0")
    @parser.feed("lqqk")  # ┌──┐ in DEC Special
    assert_equal("\u{250C}\u{2500}\u{2500}\u{2510}", row_text(0))
  end

  test "ESC ( B restores ASCII for G0" do
    @parser.feed("\e(0")
    @parser.feed("q")     # horizontal line
    @parser.feed("\e(B")
    @parser.feed("q")     # now ASCII 'q'
    assert_equal("\u{2500}q", row_text(0))
  end

  test "SO/SI switches between G0 and G1" do
    @parser.feed("\e)0")   # designate DEC Special to G1
    @parser.feed("\x0E")   # SO: activate G1
    @parser.feed("q")      # should be ─
    @parser.feed("\x0F")   # SI: activate G0
    @parser.feed("q")      # should be ASCII q
    assert_equal("\u{2500}q", row_text(0))
  end

  test "text after DCS sixel works normally" do
    @screen.cell_pixel_width = 8.0
    @screen.cell_pixel_height = 8.0
    @parser.feed("\ePq~\e\\Hello")
    # After sixel, cursor moves down; "Hello" should appear on subsequent row
    found = false
    @screen.grid.each do |r|
      text = r.map(&:char).join.rstrip
      if text.include?("Hello")
        found = true
        break
      end
    end
    assert_true(found, "Expected 'Hello' to appear in grid after sixel")
  end

  # --- Deferred wrap (pending wrap flag) ---

  test "deferred wrap: writing to last column sets pending wrap" do
    @parser.feed("ABCDEFGHIJ")  # 10 chars on 10-col screen
    assert_equal(0, @screen.cursor.row)
    assert_equal(9, @screen.cursor.col)
    assert_true(@screen.pending_wrap)
    assert_equal("ABCDEFGHIJ", row_text(0))
  end

  test "deferred wrap: cursor movement clears pending wrap without wrapping" do
    @parser.feed("ABCDEFGHIJ")  # fills row, sets pending wrap
    @parser.feed("\e[D")        # CUB 1 — move cursor back
    assert_false(@screen.pending_wrap)
    assert_equal(0, @screen.cursor.row)  # no wrap
    assert_equal(8, @screen.cursor.col)
  end

  test "deferred wrap: overwrite last column without wrapping" do
    @parser.feed("ABCDEFGHIJ")  # fills row, pending wrap
    @parser.feed("\b")          # backspace clears pending wrap, col = 8
    @parser.feed("Z")           # overwrite col 8
    assert_equal(0, @screen.cursor.row)  # still on row 0
    assert_equal("ABCDEFGHZJ", row_text(0))
  end

  test "CSI 3J clears scrollback buffer" do
    # Fill screen and scroll to generate scrollback
    6.times do |i|
      @parser.feed("Line#{i}\r\n")
    end
    assert_false(@screen.scrollback.empty?, "scrollback should have content")

    @parser.feed("\e[3J")
    assert_true(@screen.scrollback.empty?, "scrollback should be cleared")
    # Screen content should be unaffected
    assert_equal(0, @screen.cursor.col)
  end

  test "CSI Z backward tab" do
    @parser.feed("\e[10G")  # cursor to col 9 (1-indexed 10)
    assert_equal(9, @screen.cursor.col)
    @parser.feed("\e[Z")    # backward tab once → col 8
    assert_equal(8, @screen.cursor.col)
    @parser.feed("\e[Z")    # backward tab again → col 0
    assert_equal(0, @screen.cursor.col)
  end

  test "CSI b repeats preceding character" do
    @parser.feed("A\e[3b")
    assert_equal('A', @screen.grid[0][0].char)
    assert_equal('A', @screen.grid[0][1].char)
    assert_equal('A', @screen.grid[0][2].char)
    assert_equal('A', @screen.grid[0][3].char)
    assert_equal(4, @screen.cursor.col)
  end

  test "CSI b with no preceding character does nothing" do
    @parser.feed("\e[3b")
    assert_equal(0, @screen.cursor.col)
    assert_equal(' ', @screen.grid[0][0].char)
  end

  test "CSI 18t reports text area size in characters" do
    responses = []
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\e[18t")
    assert_equal(["\e[8;5;10t"], responses)
  end

  test "CSI 14t reports window size in pixels" do
    responses = []
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\e[14t")
    assert_equal(["\e[4;80;80t"], responses)  # 5*16=80, 10*8=80
  end

  test "CSI 22;0t / CSI 23;0t push and pop title" do
    @parser.feed("\e]0;Hello\x07")
    assert_equal("Hello", @screen.title)

    @parser.feed("\e[22;0t")  # push
    @parser.feed("\e]0;World\x07")
    assert_equal("World", @screen.title)

    @parser.feed("\e[23;0t")  # pop
    assert_equal("Hello", @screen.title)
  end

  test "OSC 4 query responds with palette color" do
    responses = []
    palette = { 1 => [0xffff, 0x0000, 0x0000] }
    @screen.palette_handler = ->(op, idx, *args) {
      case op
      when :get then palette[idx]
      end
    }
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\e]4;1;?\x07")
    assert_equal(["\e]4;1;rgb:ffff/0000/0000\e\\"], responses)
  end

  test "OSC 4 set calls palette handler" do
    set_calls = []
    @screen.palette_handler = ->(op, idx, *args) {
      set_calls << [op, idx, args[0]] if op == :set
    }
    @parser.feed("\e]4;5;rgb:aa/bb/cc\x07")
    assert_equal(1, set_calls.size)
    assert_equal(:set, set_calls[0][0])
    assert_equal(5, set_calls[0][1])
    assert_equal([0xaaaa, 0xbbbb, 0xcccc], set_calls[0][2])
  end

  test "OSC 10 query responds with foreground color" do
    responses = []
    @screen.palette_handler = ->(op, key, *args) {
      [0xdddd, 0xeeee, 0xffff] if op == :get && key == :fg
    }
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\e]10;?\x07")
    assert_equal(["\e]10;rgb:dddd/eeee/ffff\e\\"], responses)
  end

  test "OSC 11 set calls palette handler with :bg" do
    set_calls = []
    @screen.palette_handler = ->(op, key, *args) {
      set_calls << [op, key, args[0]] if op == :set
    }
    @parser.feed("\e]11;rgb:00/00/00\x07")
    assert_equal([[:set, :bg, [0x0000, 0x0000, 0x0000]]], set_calls)
  end

  test "OSC 12 query responds with cursor color" do
    responses = []
    @screen.palette_handler = ->(op, key, *args) {
      [0x1111, 0x2222, 0x3333] if op == :get && key == :cursor
    }
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\e]12;?\x07")
    assert_equal(["\e]12;rgb:1111/2222/3333\e\\"], responses)
  end

  test "OSC 7 sets current directory" do
    @parser.feed("\e]7;file://localhost/Users/test\x07")
    assert_equal("file://localhost/Users/test", @screen.current_directory)
  end

  test "SGR with colon sub-parameters for RGB foreground" do
    @parser.feed("\e[38:2::255:128:0mA")
    cell = @screen.grid[0][0]
    assert_equal([255, 128, 0], cell.fg)
  end

  test "SGR with colon sub-parameters for RGB background" do
    @parser.feed("\e[48:2::10:20:30mA")
    cell = @screen.grid[0][0]
    assert_equal([10, 20, 30], cell.bg)
  end

  test "SGR with colon sub-parameters for indexed color" do
    @parser.feed("\e[38:5:196mA")
    cell = @screen.grid[0][0]
    assert_equal(196, cell.fg)
  end

  test "SGR 4:3 sets curly underline" do
    @parser.feed("\e[4:3mA")
    cell = @screen.grid[0][0]
    assert_equal(3, cell.underline)
  end

  test "SGR 4:0 disables underline" do
    @parser.feed("\e[4m")  # enable
    @parser.feed("\e[4:0mA")  # disable via sub-param
    cell = @screen.grid[0][0]
    assert_false(cell.underline)
  end

  test "ESC #8 DECALN fills screen with E" do
    @parser.feed("\e#8")
    (0...@screen.rows).each do |r|
      (0...@screen.cols).each do |c|
        assert_equal('E', @screen.grid[r][c].char)
      end
    end
    assert_equal(0, @screen.cursor.row)
    assert_equal(0, @screen.cursor.col)
  end

  test "DCS +q XTGETTCAP responds with known capability" do
    responses = []
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    # Query "TN" (terminal name) — hex encoded: 544e
    parser.feed("\eP+q544e\e\\")
    assert_equal(1, responses.size)
    assert_true(responses[0].start_with?("\eP1+r544e="))
  end

  test "DCS +q XTGETTCAP responds with invalid for unknown capability" do
    responses = []
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    # Query "XX" — hex encoded: 5858
    parser.feed("\eP+q5858\e\\")
    assert_equal(["\eP0+r5858\e\\"], responses)
  end

  # --- UTF-8 resilience ---

  test "lone continuation byte produces U+FFFD" do
    @parser.feed("\x80")
    assert_equal("\u{FFFD}", row_text(0))
  end

  test "invalid lead bytes C0 C1 produce U+FFFD" do
    @parser.feed("\xC0\xC1")
    assert_equal("\u{FFFD}\u{FFFD}", row_text(0))
  end

  test "invalid lead bytes F5-FF produce U+FFFD" do
    @parser.feed("\xF5\xFF")
    assert_equal("\u{FFFD}\u{FFFD}", row_text(0))
  end

  test "truncated UTF-8 followed by ASCII produces U+FFFD then ASCII" do
    # \xE0 expects 2 continuation bytes, but 'A' follows immediately
    @parser.feed("\xE0A")
    assert_equal("\u{FFFD}A", row_text(0))
  end

  test "overlong 2-byte encoding produces U+FFFD" do
    # \xC0\x80 is overlong for U+0000
    @parser.feed("\xC0\x80")
    # C0 is invalid lead → FFFD, 0x80 lone continuation → FFFD
    assert_equal("\u{FFFD}\u{FFFD}", row_text(0))
  end

  test "truncated UTF-8 followed by ESC processes escape correctly" do
    # Start 3-byte sequence, then ESC [ H (cursor home)
    @parser.feed("X")
    @parser.feed("\xE0\x1B[H")
    # E0 truncated → FFFD, then cursor moves home, so row 0 col 0
    assert_equal(0, @screen.cursor.row)
    assert_equal(0, @screen.cursor.col)
  end

  # --- CSI parameter count limit ---

  test "CSI parameters beyond limit are discarded" do
    # Build a CSI H (cursor position) with 40 parameters (limit is 32)
    # Only first 2 matter: row=3, col=5. Rest should be silently discarded.
    params = ["3", "5"] + ["0"] * 38
    @parser.feed("\e[#{params.join(';')}H")
    # Should not crash; cursor moves to row 2, col 4 (0-indexed)
    assert_equal(2, @screen.cursor.row)
    assert_equal(4, @screen.cursor.col)
  end

  # --- OSC/DCS buffer size limits ---

  test "OSC buffer overflow aborts sequence" do
    # The OSC cap is 16MB so the parser can absorb iTerm2 inline
    # image payloads. Send a title longer than that and confirm
    # the parser bails before the terminator.
    @parser.feed("\e]0;#{'A' * (16 * 1024 * 1024 + 1)}\x07")
    assert_nil(@screen.title)
  end

  test "DCS buffer overflow aborts sequence" do
    # Temporarily lower the limit for testing
    old_limit = Echoes::Parser::DCS_BUFFER_LIMIT
    Echoes::Parser.send(:remove_const, :DCS_BUFFER_LIMIT)
    Echoes::Parser.const_set(:DCS_BUFFER_LIMIT, 100)
    begin
      responses = []
      parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
      # Send DCS +q with data exceeding the limit
      parser.feed("\eP+q#{'41' * 60}\e\\")
      # Sequence should be aborted, no response sent
      assert_equal([], responses)
    ensure
      Echoes::Parser.send(:remove_const, :DCS_BUFFER_LIMIT)
      Echoes::Parser.const_set(:DCS_BUFFER_LIMIT, old_limit)
    end
  end

  # --- SS2/SS3 single shift ---

  test "SS2 uses G2 charset for one character" do
    # Designate G2 as DEC special graphics, then SS2 + 'q' => box drawing horizontal
    @parser.feed("\e*0")       # designate G2 = DEC special
    @parser.feed("\eNq")       # SS2 + 'q'
    @parser.feed("A")          # normal ASCII
    assert_equal("\u{2500}A", row_text(0))
  end

  test "SS3 uses G3 charset for one character" do
    # Designate G3 as DEC special graphics, then SS3 + 'j' => box drawing lower-right
    @parser.feed("\e+0")       # designate G3 = DEC special
    @parser.feed("\eOj")       # SS3 + 'j'
    @parser.feed("B")          # normal ASCII
    assert_equal("\u{2518}B", row_text(0))
  end

  test "SS2 only affects one character" do
    @parser.feed("\e*0")       # designate G2 = DEC special
    @parser.feed("\eNq")       # SS2 + 'q' => box drawing
    @parser.feed("q")          # normal 'q' (G0 is still ASCII)
    assert_equal("\u{2500}q", row_text(0))
  end

  # --- OSC 133 prompt boundaries ---

  test "OSC 133 ;A opens a new command mark at the cursor row" do
    @parser.feed("\e]133;A\e\\")
    assert_equal 1, @screen.command_marks.size
    assert_equal 0, @screen.command_marks.first[:prompt_start]
  end

  test "OSC 133 ;A then ;B records prompt and input boundaries" do
    @parser.feed("\e]133;A\e\\$ \e]133;B\e\\")
    mark = @screen.command_marks.first
    assert_equal 0, mark[:prompt_start]
    assert_equal 0, mark[:input_start]
  end

  test "OSC 133 ;C then ;D records output boundaries and exit code" do
    @parser.feed("\e]133;A\e\\$ \e]133;B\e\\")
    @parser.feed("ls\r\n")
    @parser.feed("\e]133;C\e\\")
    @parser.feed("file1\r\nfile2\r\n")
    @parser.feed("\e]133;D;0\e\\")
    mark = @screen.command_marks.first
    assert_equal 1, mark[:output_start]
    assert_equal 3, mark[:output_end]
    assert_equal 0, mark[:exit_code]
  end

  test "OSC 133 ;D without an exit code stores nil" do
    @parser.feed("\e]133;A\e\\\e]133;B\e\\\e]133;C\e\\\e]133;D\e\\")
    assert_nil @screen.command_marks.first[:exit_code]
  end

  test "OSC 133 sequences also accept BEL terminator" do
    @parser.feed("\e]133;A\a")
    assert_equal 1, @screen.command_marks.size
  end

  test "output_region_for_row covers any row in [output_start, output_end)" do
    @parser.feed("\e]133;A\e\\$ \e]133;B\e\\")
    @parser.feed("ls\r\n")
    @parser.feed("\e]133;C\e\\")
    @parser.feed("file1\r\nfile2\r\nfile3\r\n")
    @parser.feed("\e]133;D;0\e\\")
    mark = @screen.command_marks.first
    output_start = mark[:output_start]
    output_end   = mark[:output_end]
    # Any row inside the region returns the same [start, end-1] pair
    region = @screen.output_region_for_row(output_start)
    assert_equal [output_start, output_end - 1], region
    region = @screen.output_region_for_row(output_end - 1)
    assert_equal [output_start, output_end - 1], region
    # Rows outside the region (the prompt row, or the row just past
    # the end) return nil.
    assert_nil @screen.output_region_for_row(0)
    assert_nil @screen.output_region_for_row(output_end)
  end

  test "output_region_for_row returns nil for an unfinished command" do
    @parser.feed("\e]133;A\e\\$ \e]133;B\e\\")
    @parser.feed("sleep 5\r\n")
    @parser.feed("\e]133;C\e\\")  # no ;D yet
    assert_nil @screen.output_region_for_row(@screen.command_marks.first[:output_start])
  end

  test "OSC 133 markers are recorded but not visible in the cell grid" do
    @parser.feed("\e]133;A\e\\$ \e]133;B\e\\")
    assert_equal "$", row_text(0)
    refute_includes row_text(0), "\e"
  end

  # --- OSC 7772 (Echoes-private commands) ---

  test "OSC 7772 bg-gradient sets a linear gradient on the screen" do
    @parser.feed("\e]7772;bg-gradient;type=linear:angle=90:colors=#1a1a2e,#16213e\a")
    bg = @screen.background
    assert_not_nil bg
    assert_equal :linear, bg[:type]
    assert_in_delta 90.0, bg[:angle], 0.001
    assert_equal 2, bg[:colors].size
    r, g, b, a = bg[:colors][0]
    assert_in_delta 0x1a / 255.0, r, 0.001
    assert_in_delta 0x1a / 255.0, g, 0.001
    assert_in_delta 0x2e / 255.0, b, 0.001
    assert_in_delta 1.0, a, 0.001
  end

  test "OSC 7772 bg-gradient with #rgb short form" do
    @parser.feed("\e]7772;bg-gradient;type=linear:angle=0:colors=#f00,#00f\a")
    r, g, b, _ = @screen.background[:colors][0]
    assert_in_delta 1.0, r, 0.001
    assert_in_delta 0.0, g, 0.001
    assert_in_delta 0.0, b, 0.001
  end

  test "OSC 7772 bg-gradient with #rrggbbaa includes alpha" do
    @parser.feed("\e]7772;bg-gradient;type=linear:angle=0:colors=#11223344,#55667788\a")
    _, _, _, a1 = @screen.background[:colors][0]
    assert_in_delta 0x44 / 255.0, a1, 0.001
  end

  test "OSC 7772 bg-clear drops the gradient" do
    @parser.feed("\e]7772;bg-gradient;type=linear:angle=0:colors=#000,#fff\a")
    assert_not_nil @screen.background
    @parser.feed("\e]7772;bg-clear\a")
    assert_nil @screen.background
  end

  test "OSC 7772 bg-gradient with fewer than 2 colors is ignored" do
    @parser.feed("\e]7772;bg-gradient;type=linear:angle=0:colors=#abc\a")
    assert_nil @screen.background
  end

  test "OSC 7772 bg-color sets a flat background" do
    @parser.feed("\e]7772;bg-color;#1a1a2e\a")
    bg = @screen.background
    assert_not_nil bg
    assert_equal :flat, bg[:type]
    assert_equal 1, bg[:colors].size
    r, g, b, a = bg[:colors][0]
    assert_in_delta 0x1a / 255.0, r, 0.001
    assert_in_delta 0x1a / 255.0, g, 0.001
    assert_in_delta 0x2e / 255.0, b, 0.001
    assert_in_delta 1.0, a, 0.001
  end

  test "OSC 7772 bg-color accepts the #rgb short form" do
    @parser.feed("\e]7772;bg-color;#0f0\a")
    r, g, b, _ = @screen.background[:colors][0]
    assert_in_delta 0.0, r, 0.001
    assert_in_delta 1.0, g, 0.001
    assert_in_delta 0.0, b, 0.001
  end

  test "OSC 7772 bg-color with a malformed color is ignored" do
    @parser.feed("\e]7772;bg-color;not-a-color\a")
    assert_nil @screen.background
  end

  test "OSC 7772 bg-clear also drops a flat background" do
    @parser.feed("\e]7772;bg-color;#000\a")
    assert_not_nil @screen.background
    @parser.feed("\e]7772;bg-clear\a")
    assert_nil @screen.background
  end

  # --- bg-fill (rectangular overlay regions) ---

  test "OSC 7772 bg-fill appends a region to the screen's bg_fills" do
    @parser.feed("\e]7772;bg-fill;color=#1a1a2e:rect=0,0,2,9\a")
    assert_equal 1, @screen.bg_fills.size
    fill = @screen.bg_fills[0]
    assert_equal [0, 0, 2, 9], fill[:rect]
    r, g, b, a = fill[:color]
    assert_in_delta 0x1a / 255.0, r, 0.001
    assert_in_delta 0x1a / 255.0, g, 0.001
    assert_in_delta 0x2e / 255.0, b, 0.001
    assert_in_delta 1.0, a, 0.001
  end

  test "OSC 7772 bg-fill calls accumulate" do
    @parser.feed("\e]7772;bg-fill;color=#aaa:rect=0,0,0,9\a")
    @parser.feed("\e]7772;bg-fill;color=#bbb:rect=4,0,4,9\a")
    assert_equal 2, @screen.bg_fills.size
    assert_equal [0, 0, 0, 9], @screen.bg_fills[0][:rect]
    assert_equal [4, 0, 4, 9], @screen.bg_fills[1][:rect]
  end

  test "OSC 7772 bg-fill with a malformed rect is ignored" do
    @parser.feed("\e]7772;bg-fill;color=#abc:rect=1,2,3\a")  # 3 nums, need 4
    assert_equal [], @screen.bg_fills
  end

  test "OSC 7772 bg-fill missing color is ignored" do
    @parser.feed("\e]7772;bg-fill;rect=0,0,1,1\a")
    assert_equal [], @screen.bg_fills
  end

  test "OSC 7772 bg-clear empties the bg_fills list" do
    @parser.feed("\e]7772;bg-fill;color=#abc:rect=0,0,0,5\a")
    assert_equal 1, @screen.bg_fills.size
    @parser.feed("\e]7772;bg-clear\a")
    assert_equal [], @screen.bg_fills
  end

  # --- capture (OSC 7772 ;capture;<path>) ---

  test "OSC 7772 capture invokes the screen's capture_handler with the path" do
    seen = []
    @screen.capture_handler = ->(path) { seen << path }
    @parser.feed("\e]7772;capture;/tmp/snap.png\a")
    assert_equal ["/tmp/snap.png"], seen
  end

  test "OSC 7772 capture with no path is a no-op" do
    seen = []
    @screen.capture_handler = ->(path) { seen << path }
    @parser.feed("\e]7772;capture;\a")
    assert_equal [], seen
  end

  test "OSC 7772 capture without a handler set is a no-op" do
    # Default screen has no capture_handler — must not raise.
    assert_nothing_raised do
      @parser.feed("\e]7772;capture;/tmp/snap.png\a")
    end
  end

  # --- OSC 7772 display-info / open-window ---

  test "OSC 7772 display-info invokes the handler and writes reply via writer" do
    writes = []
    parser = Echoes::Parser.new(@screen, writer: ->(s) { writes << s })
    @screen.display_info_handler = -> { '[{"index":0}]' }
    parser.feed("\e]7772;display-info\a")
    assert_equal ["\e]7772;display-info;[{\"index\":0}]\a"], writes
  end

  test "OSC 7772 display-info with no handler set writes nothing" do
    writes = []
    parser = Echoes::Parser.new(@screen, writer: ->(s) { writes << s })
    assert_nothing_raised do
      parser.feed("\e]7772;display-info\a")
    end
    assert_empty writes
  end

  test "OSC 7772 open-window routes args to the handler" do
    seen = []
    @screen.open_window_handler = ->(args) { seen << args }
    @parser.feed("\e]7772;open-window;display=1:program=eyJhIjoiYiJ9:fullscreen=yes\a")
    assert_equal ["display=1:program=eyJhIjoiYiJ9:fullscreen=yes"], seen
  end

  test "OSC 7772 open-window without a handler is a no-op" do
    assert_nothing_raised do
      @parser.feed("\e]7772;open-window;display=0:program=AAAA\a")
    end
  end

  test "OSC 7772 hide-pointer invokes the handler" do
    fired = 0
    @screen.hide_pointer_handler = -> { fired += 1 }
    @parser.feed("\e]7772;hide-pointer\a")
    assert_equal 1, fired
  end

  test "OSC 7772 show-pointer invokes the handler" do
    fired = 0
    @screen.show_pointer_handler = -> { fired += 1 }
    @parser.feed("\e]7772;show-pointer\a")
    assert_equal 1, fired
  end

  test "OSC 7772 hide-pointer / show-pointer without handlers are no-ops" do
    assert_nothing_raised do
      @parser.feed("\e]7772;hide-pointer\a")
      @parser.feed("\e]7772;show-pointer\a")
    end
  end

  test "OSC 7772 cell-alpha sets the screen's paint alpha and stamps subsequent cells" do
    @parser.feed("\e]7772;cell-alpha;0.4\aXY")
    assert_in_delta 0.4, @screen.instance_variable_get(:@attrs).alpha
    assert_in_delta 0.4, @screen.grid[0][0].alpha
    assert_in_delta 0.4, @screen.grid[0][1].alpha
  end

  test "OSC 7772 cell-alpha clamps out-of-range floats to [0.0, 1.0]" do
    @parser.feed("\e]7772;cell-alpha;1.7\a")
    assert_in_delta 1.0, @screen.instance_variable_get(:@attrs).alpha
    @parser.feed("\e]7772;cell-alpha;-0.5\a")
    assert_in_delta 0.0, @screen.instance_variable_get(:@attrs).alpha
  end

  test "OSC 7772 cell-alpha survives a CSI 0m SGR reset (alpha is not an SGR attr)" do
    @parser.feed("\e]7772;cell-alpha;0.3\a\e[0mA")
    assert_in_delta 0.3, @screen.grid[0][0].alpha,
                    "SGR-reset must not clear OSC-set paint alpha"
  end

  test "OSC 7772 cell-alpha with garbage value leaves alpha untouched" do
    @parser.feed("\e]7772;cell-alpha;0.5\a")
    @parser.feed("\e]7772;cell-alpha;not-a-number\a")
    assert_in_delta 0.5, @screen.instance_variable_get(:@attrs).alpha
  end

  # --- OSC 9 / 777 (notifications) ---

  test "OSC 9 invokes notification_handler with nil title and the rest as message" do
    seen = []
    @screen.notification_handler = ->(t, m) { seen << [t, m] }
    @parser.feed("\e]9;Build complete\a")
    assert_equal [[nil, "Build complete"]], seen
  end

  test "OSC 9 with empty body fires with empty message" do
    seen = []
    @screen.notification_handler = ->(t, m) { seen << [t, m] }
    @parser.feed("\e]9;\a")
    assert_equal [[nil, ""]], seen
  end

  test "OSC 777 ;notify splits title and message" do
    seen = []
    @screen.notification_handler = ->(t, m) { seen << [t, m] }
    @parser.feed("\e]777;notify;Build complete;All tests passed\a")
    assert_equal [["Build complete", "All tests passed"]], seen
  end

  test "OSC 777 ;notify with only a title still fires" do
    seen = []
    @screen.notification_handler = ->(t, m) { seen << [t, m] }
    @parser.feed("\e]777;notify;Heads up\a")
    assert_equal [["Heads up", ""]], seen
  end

  test "OSC 777 with an unknown subcommand is ignored" do
    seen = []
    @screen.notification_handler = ->(t, m) { seen << [t, m] }
    @parser.feed("\e]777;something-else;a;b\a")
    assert_empty seen
  end

  test "OSC 9 / 777 without a handler set is a no-op" do
    assert_nothing_raised do
      @parser.feed("\e]9;hello\a")
      @parser.feed("\e]777;notify;t;m\a")
    end
  end

  # --- OSC 1337 (iTerm2 inline images) ---

  test "OSC 1337 routes to Iterm2Images.handle with the rest payload" do
    require "echoes/iterm2_images"
    seen = []
    Echoes::Iterm2Images.singleton_class.send(:alias_method, :_orig_handle, :handle)
    TestHelpers.replace_singleton_method(Echoes::Iterm2Images, :handle) do |rest, screen:, writer:|
      seen << rest.dup
    end
    begin
      @parser.feed("\e]1337;File=inline=1:AAAA\a")
    ensure
      TestHelpers.replace_singleton_alias(Echoes::Iterm2Images, :handle, :_orig_handle)
      Echoes::Iterm2Images.singleton_class.send(:remove_method, :_orig_handle)
    end
    assert_equal ["File=inline=1:AAAA"], seen
  end

  # --- APC (Application Program Command, kitty graphics) ---

  test "APC + G prefix routes to KittyGraphics.handle_chunk" do
    require "echoes/kitty_graphics"
    seen = []
    Echoes::KittyGraphics.singleton_class.send(:alias_method, :_orig_hc, :handle_chunk)
    TestHelpers.replace_singleton_method(Echoes::KittyGraphics, :handle_chunk) do |state, meta, payload, screen:, writer:|
      seen << [meta.dup, payload.dup]
    end
    begin
      @parser.feed("\e_Ga=T,f=100,i=1;AAAA\e\\")
    ensure
      TestHelpers.replace_singleton_alias(Echoes::KittyGraphics, :handle_chunk, :_orig_hc)
      Echoes::KittyGraphics.singleton_class.send(:remove_method, :_orig_hc)
    end
    assert_equal 1, seen.size
    assert_equal "a=T,f=100,i=1", seen[0][0]
    assert_equal "AAAA",          seen[0][1]
  end

  test "APC terminated by BEL also dispatches" do
    require "echoes/kitty_graphics"
    seen = []
    Echoes::KittyGraphics.singleton_class.send(:alias_method, :_orig_hc, :handle_chunk)
    TestHelpers.replace_singleton_method(Echoes::KittyGraphics, :handle_chunk) do |state, meta, payload, screen:, writer:|
      seen << meta.dup
    end
    begin
      @parser.feed("\e_Ga=T;\a")
    ensure
      TestHelpers.replace_singleton_alias(Echoes::KittyGraphics, :handle_chunk, :_orig_hc)
      Echoes::KittyGraphics.singleton_class.send(:remove_method, :_orig_hc)
    end
    assert_equal ["a=T"], seen
  end

  test "APC without G prefix is silently ignored" do
    require "echoes/kitty_graphics"
    seen = []
    Echoes::KittyGraphics.singleton_class.send(:alias_method, :_orig_hc, :handle_chunk)
    TestHelpers.replace_singleton_method(Echoes::KittyGraphics, :handle_chunk) do |*_, **_|
      seen << :called
    end
    begin
      @parser.feed("\e_X-something-else\e\\")
    ensure
      TestHelpers.replace_singleton_alias(Echoes::KittyGraphics, :handle_chunk, :_orig_hc)
      Echoes::KittyGraphics.singleton_class.send(:remove_method, :_orig_hc)
    end
    assert_empty seen
  end
end

class Echoes::ParserScrollRegionValidationTest < Test::Unit::TestCase
  setup do
    @screen = Echoes::Screen.new(rows: 10, cols: 10)
    @parser = Echoes::Parser.new(@screen)
  end

  test "DECSTBM with top >= bottom is ignored" do
    @parser.feed("\e[3;6r")
    @parser.feed("\e[8;4r")
    assert_equal [2, 5], [@screen.scroll_top, @screen.scroll_bottom]
    @parser.feed("\e[5;5r")
    assert_equal [2, 5], [@screen.scroll_top, @screen.scroll_bottom]
  end

  test "DECSTBM treats 0 as the default for either end" do
    @parser.feed("\e[3;6r")
    @parser.feed("\e[0;0r")
    assert_equal [0, 9], [@screen.scroll_top, @screen.scroll_bottom]
  end

  test "DECSTBM homes to the region top in origin mode" do
    @parser.feed("\e[?6h\e[4;8r")
    assert_equal 3, @screen.cursor.row
    assert_equal 0, @screen.cursor.col
  end
end

class Echoes::ParserPrivateCsiDispatchTest < Test::Unit::TestCase
  setup do
    @screen = Echoes::Screen.new(rows: 10, cols: 10)
    @parser = Echoes::Parser.new(@screen)
  end

  test "a ?-flagged CSI is not run as its plain ANSI meaning" do
    @parser.feed("\e[?4m")        # XTQMODKEYS query, not SGR 4
    @parser.feed("x")
    assert_equal false, @screen.grid[0][0].underline

    @parser.feed("\e[3;6r\e[5;5H")
    @parser.feed("\e[?1r")        # XTRESTORE, not DECSTBM
    assert_equal [2, 5], [@screen.scroll_top, @screen.scroll_bottom]
    assert_equal [4, 4], [@screen.cursor.row, @screen.cursor.col]
  end

  test "an intermediate-byte CSI that isn't implemented is ignored" do
    @parser.feed("ab\e[1;1H\e[2 @")   # SL (shift left), not ICH
    assert_equal 'ab', @screen.grid[0].map(&:char).join.rstrip
  end

  test "DECSET / DECRST and DECSTR / DECSCUSR still work" do
    @parser.feed("\e[?25l")
    refute @screen.cursor.visible
    @parser.feed("\e[?25h")
    assert @screen.cursor.visible
    @parser.feed("\e[3 q")
    assert_equal 3, @screen.cursor_style
    @parser.feed("\e[!p")
    assert_equal 0, @screen.cursor_style
  end
end

class Echoes::ParserDcsIgnoreTest < Test::Unit::TestCase
  setup do
    @screen = Echoes::Screen.new(rows: 5, cols: 20)
    @parser = Echoes::Parser.new(@screen)
  end

  test "an unknown DCS is swallowed up to ST instead of printed" do
    @parser.feed("\ePtmux;\e\e]0;hi\a\e\\after")
    assert_equal 'after', @screen.grid[0].map(&:char).join.rstrip
  end

  test "DECRQSS is swallowed rather than fed to the sixel decoder" do
    @parser.feed("\eP$qm\e\\ok")
    assert_equal 'ok', @screen.grid[0].map(&:char).join.rstrip
    assert_nil @screen.grid[0][0].multicell
  end

  test "XTGETTCAP still gets a reply" do
    responses = []
    parser = Echoes::Parser.new(@screen, writer: ->(s) { responses << s })
    parser.feed("\eP+q#{'TN'.unpack1('H*')}\e\\")
    assert_equal 1, responses.size
    assert_match(/\AP1\+r/, responses.first.delete_prefix("\e"))
  end
end

class Echoes::ParserSgrColorFormsTest < Test::Unit::TestCase
  setup do
    @screen = Echoes::Screen.new(rows: 5, cols: 20)
    @parser = Echoes::Parser.new(@screen)
  end

  test "SGR 58;2;r;g;b (semicolon form) sets the underline colour" do
    @parser.feed("\e[4m\e[58;2;1;4;7mx")
    cell = @screen.grid[0][0]
    assert_equal [1, 4, 7], cell.underline_color
    assert_equal false, cell.bold
    assert_equal false, cell.inverse
    @parser.feed("\e[59my")
    assert_nil @screen.grid[0][1].underline_color
  end

  test "SGR 38:2:R:G:B (five colon elements) sets a truecolour foreground" do
    @parser.feed("\e[38:2:255:0:0mx")
    assert_equal [255, 0, 0], @screen.grid[0][0].fg
    @parser.feed("\e[48:2::0:255:0my")
    assert_equal [0, 255, 0], @screen.grid[0][1].bg
    @parser.feed("\e[58:2:1:0:128:255mz")
    assert_equal [0, 128, 255], @screen.grid[0][2].underline_color
  end

  test "SGR 0 keeps the OSC 8 hyperlink in progress" do
    @parser.feed("\e]8;;http://x\a\e[0mA\e]8;;\aB")
    assert_equal 'http://x', @screen.grid[0][0].hyperlink
    assert_nil @screen.grid[0][1].hyperlink
  end
end

class Echoes::ParserStringOverflowTest < Test::Unit::TestCase
  test "a DCS past the buffer limit is swallowed to ST, not printed" do
    screen = Echoes::Screen.new(rows: 5, cols: 20)
    parser = Echoes::Parser.new(screen)
    payload = "?".b * (Echoes::Parser::DCS_BUFFER_LIMIT + 2048)
    parser.feed("\ePq#{payload}\e\\ok")
    assert_equal 'ok', screen.grid[0].map(&:char).join.rstrip
  end

  test "bg-fill regions are capped" do
    screen = Echoes::Screen.new(rows: 5, cols: 20)
    parser = Echoes::Parser.new(screen)
    (Echoes::Parser::BG_FILLS_LIMIT + 50).times do
      parser.feed("\e]7772;bg-fill;color=#112233:rect=0,0,1,1\a")
    end
    assert_equal Echoes::Parser::BG_FILLS_LIMIT, screen.bg_fills.size
  end
end

class Echoes::ParserAlternateScrollTest < Test::Unit::TestCase
  test "mode 1007 toggles alternate scroll, which defaults to on" do
    screen = Echoes::Screen.new(rows: 5, cols: 10)
    parser = Echoes::Parser.new(screen)
    assert screen.alternate_scroll?
    parser.feed("\e[?1007l")
    refute screen.alternate_scroll?
    parser.feed("\e[?1007h")
    assert screen.alternate_scroll?
  end
end

class Echoes::ParserKeyboardProtocolTest < Test::Unit::TestCase
  setup do
    @screen = Echoes::Screen.new(rows: 5, cols: 10)
    @responses = []
    @parser = Echoes::Parser.new(@screen, writer: ->(s) { @responses << s })
  end

  test "CSI > flags u pushes" do
    @parser.feed("\e[>1u")
    assert_equal 1, @screen.keyboard_flags
    @parser.feed("\e[>15u")
    assert_equal 15, @screen.keyboard_flags
  end

  test "CSI > u pushes zero" do
    @parser.feed("\e[>1u\e[>u")
    assert_equal 0, @screen.keyboard_flags
    @parser.feed("\e[<u")
    assert_equal 1, @screen.keyboard_flags
  end

  test "CSI < n u pops n entries, default one" do
    @parser.feed("\e[>1u\e[>2u\e[>4u")
    @parser.feed("\e[<u")
    assert_equal 2, @screen.keyboard_flags
    @parser.feed("\e[<2u")
    assert_equal 0, @screen.keyboard_flags
  end

  test "CSI = flags ; mode u sets" do
    @parser.feed("\e[=1u")
    assert_equal 1, @screen.keyboard_flags
    @parser.feed("\e[=8;2u")
    assert_equal 9, @screen.keyboard_flags
    @parser.feed("\e[=1;3u")
    assert_equal 8, @screen.keyboard_flags
  end

  test "CSI ? u reports the current flags" do
    @parser.feed("\e[?u")
    assert_equal ["\e[?0u"], @responses
    @parser.feed("\e[>5u\e[?u")
    assert_equal "\e[?5u", @responses.last
  end

  test "plain CSI u still restores the cursor" do
    @parser.feed("\e[3;4H\e[s\e[1;1H\e[u")
    assert_equal [2, 3], [@screen.cursor.row, @screen.cursor.col]
    assert_equal 0, @screen.keyboard_flags
  end
end

class Echoes::ParserModifyOtherKeysTest < Test::Unit::TestCase
  setup do
    @screen = Echoes::Screen.new(rows: 5, cols: 10)
    @responses = []
    @parser = Echoes::Parser.new(@screen, writer: ->(s) { @responses << s })
  end

  test "CSI > 4 ; level m sets the level" do
    @parser.feed("\e[>4;2m")
    assert_equal 2, @screen.modify_other_keys
    @parser.feed("\e[>4;1m")
    assert_equal 1, @screen.modify_other_keys
    @parser.feed("\e[>4;0m")
    assert_equal 0, @screen.modify_other_keys
  end

  test "CSI > 4 m and CSI > m reset it; other resources are ignored" do
    @parser.feed("\e[>4;2m\e[>4m")
    assert_equal 0, @screen.modify_other_keys
    @parser.feed("\e[>4;2m\e[>m")
    assert_equal 0, @screen.modify_other_keys
    @parser.feed("\e[>4;2m\e[>1;3m")
    assert_equal 2, @screen.modify_other_keys
  end

  test "levels above 2 are clamped" do
    @parser.feed("\e[>4;7m")
    assert_equal 2, @screen.modify_other_keys
  end

  test "CSI ? 4 m reports the level" do
    @parser.feed("\e[?4m")
    assert_equal ["\e[>4;0m"], @responses
    @parser.feed("\e[>4;2m\e[?4m")
    assert_equal "\e[>4;2m", @responses.last
  end

  test "plain SGR and the xterm sequences do not disturb each other" do
    @parser.feed("\e[>4;2m\e[1;31mX")
    assert_equal 2, @screen.modify_other_keys
    assert @screen.grid[0][0].bold
  end
end
