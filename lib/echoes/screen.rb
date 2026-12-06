# frozen_string_literal: true

require 'set'

module Echoes
  class Screen
    attr_reader :rows, :cols, :cursor, :grid, :scrollback, :dirty_rows,
                :command_marks
    attr_accessor :cell_pixel_width, :cell_pixel_height, :title, :current_directory,
                  :pending_wrap, :background, :bg_fills
    # Tracks what kitty-graphics images are currently visible on
    # this pane's grid. Each entry: {image_id:, anchor_row:,
    # anchor_col:, cell_cols:, cell_rows:, x_off:, y_off:, image:}.
    # image: is the {rgba:, width:, height:} hash put_kitty_image
    # received (held by reference, not a deep copy — the parser's
    # bitmap cache and the placement share the same object so a
    # later a=d ;d=I … can delete by image id without re-decoding).
    attr_reader :placements, :scroll_top, :scroll_bottom
    # Optional `->(placement) {…}` callback set by the GUI in
    # wire_screen_handlers. Runs once per placement just before it
    # leaves @placements — used to release the retained
    # NSBitmapImageRep on animated images so the underlying GIF
    # bytes can deallocate. nil-safe; Screen itself has no AppKit
    # knowledge.
    attr_accessor :placement_disposer

    # Drop placements matching the block (or all, when no block) —
    # running the disposer on each one first so any per-placement
    # cleanup (animated rep release) happens before the entry goes
    # away. Single funnel for every placement-removal site so we
    # never forget the disposer.
    def dispose_placements!(&filter)
      if filter
        keep, drop = @placements.partition { |p| !filter.call(p) }
        drop.each { |p| @placement_disposer&.call(p) }
        @placements = keep
      else
        @placements.each { |p| @placement_disposer&.call(p) }
        @placements.clear
      end
    end

    def self.scrollback_limit
      Echoes.config.scrollback_limit
    end

    def initialize(rows: 24, cols: 80)
      @rows = rows
      @cols = cols
      @cursor = Cursor.new
      @attrs = Cell.new
      @grid = Array.new(rows) { Array.new(cols) { Cell.new } }
      @line_wrapped = Array.new(rows, false)
      @scroll_top = 0
      @scroll_bottom = rows - 1
      @saved_cursor = nil
      @scrollback = []
      @scrollback_wrapped = []
      @cell_pixel_width = 8.0
      @cell_pixel_height = 16.0
      @application_cursor_keys = false
      @bracketed_paste_mode = false
      @keyboard_stacks = { main: [], alt: [] }
      @modify_other_keys = 0  # xterm CSI > 4 ; level m
      @focus_reporting = false
      @sync_active = false  # DEC private mode 2026 (synchronized output)
      @auto_wrap = true
      @mouse_tracking = :off   # :off, :x10, :normal, :button_event, :any_event
      @mouse_encoding = :default  # :default, :sgr
      @origin_mode = false
      @insert_mode = false
      @application_keypad = false
      @cursor_style = 0  # 0=default, 1=blinking block, 2=steady block, 3=blinking underline, 4=steady underline, 5=blinking bar, 6=steady bar
      @using_alt_screen = false
      @charset_g0 = :ascii  # :ascii or :dec_special
      @charset_g1 = :ascii
      @charset_g2 = :ascii
      @charset_g3 = :ascii
      @active_charset = 0   # 0 = G0, 1 = G1
      @single_shift = nil   # nil, 2, or 3 (for SS2/SS3)
      @tab_stops = default_tab_stops
      @main_grid = nil
      @main_cursor = nil
      @main_scroll_top = nil
      @main_scroll_bottom = nil
      @main_saved_cursor = nil
      @main_scrollback = nil
      @pending_wrap = false
      @last_char = nil
      @title_stack = []
      @placements = []
      @dirty_rows = Set.new((0...rows).to_a)
      @bg_fills = []  # OSC 7772 ;bg-fill regions; each: {rect:[r1,c1,r2,c2], color:[r,g,b,a]}
      # OSC 133 prompt-boundary markers: each entry is a Hash with
      # :prompt_start / :input_start / :output_start / :output_end /
      # :exit_code keys, where the row values are *visual* row indices —
      # `scrollback_size + grid_row` at the moment the marker was seen.
      # When scrollback shifts off the front, mark rows decrement so
      # they keep pointing at the same content; marks that fall before
      # the scrollback floor are dropped.
      @command_marks = []
      @current_command_mark = nil
    end

    MAX_COMBINING_MARKS = 16

    DEC_SPECIAL = {
      '`' => "\u{25C6}", 'a' => "\u{2592}", 'b' => "\u{2409}", 'c' => "\u{240C}",
      'd' => "\u{240D}", 'e' => "\u{240A}", 'f' => "\u{00B0}", 'g' => "\u{00B1}",
      'h' => "\u{2424}", 'i' => "\u{240B}", 'j' => "\u{2518}", 'k' => "\u{2510}",
      'l' => "\u{250C}", 'm' => "\u{2514}", 'n' => "\u{253C}", 'o' => "\u{23BA}",
      'p' => "\u{23BB}", 'q' => "\u{2500}", 'r' => "\u{23BC}", 's' => "\u{23BD}",
      't' => "\u{251C}", 'u' => "\u{2524}", 'v' => "\u{2534}", 'w' => "\u{252C}",
      'x' => "\u{2502}", 'y' => "\u{2264}", 'z' => "\u{2265}", '{' => "\u{03C0}",
      '|' => "\u{2260}", '}' => "\u{00A3}", '~' => "\u{00B7}",
    }.freeze

    # Set the current paint alpha (0.0 = transparent, 1.0 = opaque) so
    # subsequent `put_char` / `put_multicell` cells inherit it via
    # `@attrs`. Driven by OSC 7772 `cell-alpha;<float>` from a child
    # process (e.g. przn's fade animation). Lives outside SGR so a
    # CSI 0m reset inside the faded region doesn't snap alpha back to
    # opaque mid-paragraph.
    def set_paint_alpha(v)
      @attrs.alpha = v.to_f.clamp(0.0, 1.0)
    end

    def put_char(c)
      if c.bytesize == 1
        if @single_shift
          cs = @single_shift == 2 ? @charset_g2 : @charset_g3
          @single_shift = nil
        else
          cs = @active_charset == 0 ? @charset_g0 : @charset_g1
        end
        if cs == :dec_special
          c = DEC_SPECIAL.fetch(c, c)
        end
      end

      # Combining characters: append to previous cell
      if combining?(c)
        col = @pending_wrap ? @cursor.col : [0, @cursor.col - 1].max
        col -= 1 if col > 0 && @grid[@cursor.row][col].width == 0
        cell = @grid[@cursor.row][col]
        # Each mark re-copies the cell's string, and the renderer
        # shapes the whole thing every frame, so past a handful
        # (Zalgo is about 10 per base) the rest are dropped rather
        # than letting a stream of U+0301 build a megabyte cell.
        return if cell.char.length > MAX_COMBINING_MARKS
        cell.char += c
        @last_char = cell.char
        return
      end

      w = char_width(c)

      if @auto_wrap
        # Deferred wrap: if the previous character set the flag, wrap now
        if @pending_wrap
          @pending_wrap = false
          @line_wrapped[@cursor.row] = true
          @cursor.col = 0
          line_feed
        end

        # Wide char at last column: doesn't fit, wrap first
        if w == 2 && @cursor.col == @cols - 1
          @grid[@cursor.row][@cursor.col].reset!
          @line_wrapped[@cursor.row] = true
          @cursor.col = 0
          line_feed
        end
      else
        # No wrap: clamp cursor to last column
        if w == 2 && @cursor.col >= @cols - 1
          @cursor.col = @cols - 2
        elsif @cursor.col >= @cols
          @cursor.col = @cols - 1
        end
      end

      # `partial: true` so writing a plain char into a cell that's `:cont`
      # of a larger multicell (e.g. text overlaying a full-screen kitty
      # background image) only clears that single cell, instead of
      # cascading up to the anchor and wiping the whole rect — which
      # would also nuke any later text multicell anchors sitting inside
      # the same rect.
      erase_multicell_at(@cursor.row, @cursor.col, partial: true)

      if @insert_mode
        row = @grid[@cursor.row]
        w.times { row.pop; row.insert(@cursor.col, Cell.new) }
      end

      cell = @grid[@cursor.row][@cursor.col]
      cell.copy_from(@attrs)
      cell.char = c
      cell.width = w

      if w == 2 && @cursor.col + 1 < @cols
        # Mark the next cell as a continuation (width 0)
        next_cell = @grid[@cursor.row][@cursor.col + 1]
        next_cell.reset!
        next_cell.width = 0
      end

      mark_dirty(@cursor.row)

      @cursor.col += w
      if @cursor.col >= @cols
        @cursor.col = @cols - 1
        @pending_wrap = true if @auto_wrap
      end

      @last_char = c
    end

    # CSI counts come straight off the wire, so every n.times below
    # clamps n to what could possibly change the grid; `\e[999999999S`
    # otherwise spins for minutes.
    def repeat_char(n = 1)
      return unless @last_char

      [n, @rows * @cols].min.times { put_char(@last_char) }
    end

    def put_multicell(text, scale:, width:, frac_n:, frac_d:, valign:, halign:,
                       family: nil, flip_h: false, flip_v: false, grid: false)
      mc_rows = scale

      if width > 0
        # Explicit width: entire text in one block of scale*width cols × scale rows
        place_multicell_block(text, scale * width, mc_rows, scale, frac_n, frac_d, valign, halign, family, flip_h, flip_v)
      elsif halign != 0
        # h= is set: render the whole string as one block of
        # `scale × source_chars` cells, so the renderer's halign math
        # has room to center / right-align the glyphs. The spec only
        # mandates h= when the glyphs are smaller than the block
        # (fractional n<d), but extending it to non-fractional /
        # proportional text is a natural superset — other terminals
        # just ignore the attribute. With a proportional family we
        # widen the block to `max(scale × source_chars, measured)` so
        # the text never overflows but still gets visible side
        # margins for centering.
        source_chars = text.each_grapheme_cluster.sum { |g| char_width(g) }
        mc_cols = scale * source_chars
        if family && @glyph_measurer && @cell_pixel_width && @cell_pixel_width > 0
          measured_cells = measured_multicell_cols(text, family, scale, frac_n, frac_d)
          mc_cols = [mc_cols, measured_cells].max if measured_cells
        end
        mc_cols = [mc_cols, 1].max
        place_multicell_block(text, mc_cols, mc_rows, scale, frac_n, frac_d, valign, halign, family, flip_h, flip_v)
      elsif family && @glyph_measurer && @cell_pixel_width && @cell_pixel_width > 0
        # `grid=1` reserves `scale × source_chars` cells, the count the
        # auto-width branch produces. The measured width differs from
        # line to line even at the same display width (a CJK fallback
        # glyph is not exactly 2 × M wide, a font's space is not one
        # cell wide), so lines that must end at the same column, like
        # the padded lines of a code block with a background, ask for
        # this.
        #
        # Otherwise reserve the width the host measures for the text in
        # this font, rounded up to whole cells, so the next run starts
        # where the glyphs end. With the cell-grid count a font
        # narrower than the grid leaves a gap after every run, which
        # shows wherever a line is split into runs (bold, a color).
        # The measure never exceeds the grid count: emitters lay a line
        # out in grid columns, and a font wider than the grid reserving
        # more would wrap the rest of the line early, or drop a run
        # wider than the screen. Its glyphs overhang instead.
        source_chars = text.each_grapheme_cluster.sum { |g| char_width(g) }
        mc_cols = scale * source_chars
        unless grid
          measured_cells = measured_multicell_cols(text, family, scale, frac_n, frac_d)
          mc_cols = [mc_cols, measured_cells].min if measured_cells
        end
        mc_cols = [mc_cols, 1].max
        place_multicell_block(text, mc_cols, mc_rows, scale, frac_n, frac_d, valign, halign, family, flip_h, flip_v)
      else
        # Auto width: each grapheme gets its own block (monospace
        # assumption — fine for the configured terminal font).
        text.each_grapheme_cluster do |grapheme|
          cw = char_width(grapheme)
          mc_cols = scale * cw
          place_multicell_block(grapheme, mc_cols, mc_rows, scale, frac_n, frac_d, valign, halign, family, flip_h, flip_v)
        end
      end
    end

    # Cells the host measures `text` to take in `family`, measured in
    # the bold variant when the current attributes are bold, as the
    # renderer draws it. nil when the measure is not a finite number,
    # so the caller keeps its cell-grid count.
    private def measured_multicell_cols(text, family, scale, frac_n, frac_d)
      measured_px = @glyph_measurer.call(text, family, scale, frac_n, frac_d, @attrs.bold).to_f
      return unless measured_px.finite?

      (measured_px / @cell_pixel_width).ceil
    end

    # Place a Kitty-graphics-protocol image as a multicell anchor.
    # `rgba` is a Ruby string of width*height*4 bytes (RGBA8, top
    # row first). `cells_w` / `cells_h` come from the wire's `c=` /
    # `r=` options; when nil we size to the image's natural pixel
    # dims divided by cell pixel size. `suppress_cursor` honors the
    # `C=1` request to leave the cursor where it was.
    #
    # The renderer is format-agnostic: it just blits `multicell.sixel`'s
    # RGBA into the reserved cell rect, so we reuse that storage key
    # rather than introducing a parallel `:image` key.
    def put_kitty_image(image: nil, rgba: nil, width: nil, height: nil,
                         cells_w: nil, cells_h: nil,
                         px_x_offset: 0, px_y_offset: 0,
                         suppress_cursor: false, image_id: nil, z_index: 0)
      # Two callsite shapes are supported. New callers (the
      # decoder dispatchers in kitty_graphics.rb / iterm2_images.rb)
      # pass `image:` carrying either {rgba:, width:, height:} for
      # static images or the animated-image hash from
      # AppKitPng.animated_image_from. Older callers pass the
      # individual rgba/width/height kwargs — we wrap them.
      image ||= {rgba: rgba, width: width, height: height} if rgba
      return unless image
      width  = image[:width].to_i
      height = image[:height].to_i
      return if width <= 0 || height <= 0
      # Static images carry rgba; animated images carry the
      # NSBitmapImageRep instead. Either is acceptable.
      return if image[:rgba].nil? && image[:cg_image].nil? && !image[:animated]
      return if @cell_pixel_width.to_f <= 0 || @cell_pixel_height.to_f <= 0

      mc_cols = cells_w && cells_w > 0 ? cells_w : (width  / @cell_pixel_width ).ceil
      mc_rows = cells_h && cells_h > 0 ? cells_h : (height / @cell_pixel_height).ceil
      mc_cols = [mc_cols, 1].max
      mc_rows = [mc_rows, 1].max
      if suppress_cursor
        # C=1 (slide-presentation mode): anchor at the current
        # cursor without wrapping or scrolling. A multi-image
        # slideshow would otherwise accumulate a cumulative
        # scroll offset every time an image landed near the
        # bottom, dragging earlier rows off-screen. Oversize
        # placements are registered at the cursor anyway — only
        # the cells inside the grid get reserved as multicell
        # anchors / continuations; the rest of the image draws
        # via the GUI's blit pass and clips at the pane rect.
        # (Used to bail out entirely on oversize; presentation
        # clients prefer "show what fits" to "show nothing.")
      else
        return if mc_cols > @cols || mc_rows > @rows
        if @cursor.col + mc_cols > @cols
          @cursor.col = 0
          line_feed
        end
        while @cursor.row + mc_rows > @rows
          scroll_up(1)
          @cursor.row = [@cursor.row - 1, 0].max
        end
      end

      anchor_row = @cursor.row
      anchor_col = @cursor.col

      # How many cells of the multicell footprint actually land
      # inside the grid. For images that fit, this equals the full
      # mc_cols / mc_rows; oversize C=1 placements get clamped so
      # we never index past `@grid`. The placement entry below
      # still records the full mc_cols × mc_rows so the GUI draws
      # the unclipped image and the pane-rect clip handles the
      # overflowing pixels.
      reservable_cols = [mc_cols, @cols - anchor_col].min
      reservable_rows = [mc_rows, @rows - anchor_row].min
      return if reservable_cols < 1 || reservable_rows < 1

      # `partial: true` so a kitty image placed on top of an existing
      # full-screen background image's :cont cells (different row from
      # that bg's anchor) only claims its own rect, instead of
      # cascading up to the bg anchor and wiping the whole 80x30 — which
      # would also nuke any text multicell anchors already placed inside
      # the bg's rect (the slide title, body paragraphs above the <img>).
      reservable_rows.times do |dr|
        reservable_cols.times do |dc|
          erase_multicell_at(anchor_row + dr, anchor_col + dc, partial: true)
        end
      end

      anchor = @grid[anchor_row][anchor_col]
      anchor.reset!
      anchor.char = " "
      anchor.width = 1
      # Multicell anchor reserves the cell rect (cursor flow,
      # `:cont` neighbors stay skipped by the renderer); the
      # actual image is drawn by the GUI's placement re-blit
      # pass off `screen.placements`, not via mc[:sixel]. Keeps
      # the kitty path independent of the cell loop so deletes,
      # scrolls, and font changes affect drawing through one
      # code path. `cols` / `rows` carry the *full* image extent
      # — the GUI uses those for the pixel draw rect — even when
      # only `reservable_*` of those cells actually fit on the
      # grid.
      anchor.multicell = {
        cols: mc_cols, rows: mc_rows, scale: 1,
        frac_n: 0, frac_d: 0, valign: 0, halign: 0,
      }

      reservable_rows.times do |dr|
        reservable_cols.times do |dc|
          next if dr == 0 && dc == 0
          cont = @grid[anchor_row + dr][anchor_col + dc]
          cont.reset!
          cont.multicell = :cont
        end
      end

      # A program redrawing the same image at the same spot (a slide
      # tool re-sending `a=p,i=1,C=1` on every frame) replaces its
      # earlier placement instead of stacking another one on top.
      if image_id
        dispose_placements! do |p|
          p[:image_id] == image_id && p[:anchor_row] == anchor_row && p[:anchor_col] == anchor_col
        end
      end

      # Record the placement BEFORE any post-place scroll fires —
      # if the cursor advance below pushes us past the bottom and
      # triggers scroll_up, that path needs the placement already
      # in @placements so its anchor_row gets decremented along
      # with the rest of the content.
      image[:refs] = image[:refs].to_i + 1   # see KittyGraphics.release_image_if_unreferenced
      @placements << {
        image_id:   image_id,
        anchor_row: anchor_row,
        anchor_col: anchor_col,
        cell_cols:  mc_cols,
        cell_rows:  mc_rows,
        x_off:      px_x_offset.to_i,
        y_off:      px_y_offset.to_i,
        z_index:    z_index.to_i,
        image:      image,
      }

      unless suppress_cursor
        # Sixel parity: cursor lands at column 0 of the row after
        # the image. If that row is past the bottom, scroll.
        @cursor.col = 0
        @cursor.row += mc_rows
        while @cursor.row >= @rows
          scroll_up(1)
          @cursor.row -= 1
        end
      end

      mark_all_dirty
    end

    def put_sixel(data, params)
      decoder = SixelDecoder.new(params).decode(data)
      return if decoder.width == 0 || decoder.height == 0

      mc_cols = (decoder.width / @cell_pixel_width).ceil
      mc_rows = (decoder.height / @cell_pixel_height).ceil

      return if mc_cols > @cols || mc_rows > @rows

      # Wrap if it doesn't fit on current line
      if @cursor.col + mc_cols > @cols
        @cursor.col = 0
        line_feed
      end

      # Scroll if block doesn't fit vertically
      while @cursor.row + mc_rows > @rows
        scroll_up(1)
        @cursor.row = [@cursor.row - 1, 0].max
      end

      anchor_row = @cursor.row
      anchor_col = @cursor.col

      # Erase existing cells in the block area. `partial: true` for the
      # same reason as put_kitty_image: a sixel placed inside an existing
      # full-screen multicell (e.g. a bg image) must only claim its own
      # rect, not cascade up to the bg anchor and wipe everything.
      mc_rows.times do |dr|
        mc_cols.times do |dc|
          erase_multicell_at(anchor_row + dr, anchor_col + dc, partial: true)
        end
      end

      # Set anchor cell with sixel data
      anchor = @grid[anchor_row][anchor_col]
      anchor.reset!
      anchor.char = " "
      anchor.width = 1
      anchor.multicell = {
        cols: mc_cols, rows: mc_rows, scale: 1,
        frac_n: 0, frac_d: 0, valign: 0, halign: 0,
        sixel: { width: decoder.width, height: decoder.height, rgba: decoder.to_rgba }
      }

      # Mark continuation cells
      mc_rows.times do |dr|
        mc_cols.times do |dc|
          next if dr == 0 && dc == 0
          cont = @grid[anchor_row + dr][anchor_col + dc]
          cont.reset!
          cont.multicell = :cont
        end
      end

      @cursor.col = 0
      @cursor.row = [anchor_row + mc_rows, @rows - 1].min
    end

    def move_cursor(row, col)
      @pending_wrap = false
      if @origin_mode
        @cursor.row = (row + @scroll_top).clamp(@scroll_top, @scroll_bottom)
      else
        @cursor.row = clamp_row(row)
      end
      @cursor.col = clamp_col(col)
    end

    def move_cursor_up(n = 1)
      @pending_wrap = false
      top = @cursor.row >= @scroll_top ? @scroll_top : 0
      @cursor.row = [top, @cursor.row - n].max
    end

    def move_cursor_down(n = 1)
      @pending_wrap = false
      bottom = @cursor.row <= @scroll_bottom ? @scroll_bottom : @rows - 1
      @cursor.row = [bottom, @cursor.row + n].min
    end

    def move_cursor_next_line(n = 1)
      @pending_wrap = false
      bottom = @cursor.row <= @scroll_bottom ? @scroll_bottom : @rows - 1
      @cursor.row = [bottom, @cursor.row + n].min
      @cursor.col = 0
    end

    def move_cursor_prev_line(n = 1)
      @pending_wrap = false
      top = @cursor.row >= @scroll_top ? @scroll_top : 0
      @cursor.row = [top, @cursor.row - n].max
      @cursor.col = 0
    end

    def move_cursor_forward(n = 1)
      @pending_wrap = false
      @cursor.col = [@cols - 1, @cursor.col + n].min
    end

    def move_cursor_backward(n = 1)
      @pending_wrap = false
      @cursor.col = [0, @cursor.col - n].max
    end

    def carriage_return
      @pending_wrap = false
      @cursor.col = 0
    end

    def line_feed
      @pending_wrap = false
      if @cursor.row == @scroll_bottom
        scroll_up(1)
      else
        @cursor.row = [@cursor.row + 1, @rows - 1].min
      end
    end

    def reverse_index
      @pending_wrap = false
      if @cursor.row == @scroll_top
        scroll_down(1)
      else
        @cursor.row = [0, @cursor.row - 1].max
      end
    end

    def tab
      @pending_wrap = false
      next_stop = @tab_stops.find { |s| s > @cursor.col }
      @cursor.col = next_stop ? [next_stop, @cols - 1].min : @cols - 1
    end

    def backward_tab(n = 1)
      @pending_wrap = false
      [n, @cols].min.times do
        prev_stop = @tab_stops.reverse.find { |s| s < @cursor.col }
        @cursor.col = prev_stop || 0
      end
    end

    def set_tab_stop
      @tab_stops << @cursor.col unless @tab_stops.include?(@cursor.col)
      @tab_stops.sort!
    end

    def clear_tab_stop(mode = 0)
      case mode
      when 0
        @tab_stops.delete(@cursor.col)
      when 3
        @tab_stops.clear
      end
    end

    def backspace
      @pending_wrap = false
      @cursor.col = [0, @cursor.col - 1].max
    end

    def erase_in_display(mode = 0)
      @pending_wrap = false
      case mode
      when 0
        @line_wrapped[@cursor.row] = false
        erase_in_line(0)
        ((@cursor.row + 1)...@rows).each { |r| clear_row(r); @line_wrapped[r] = false; mark_dirty(r) }
      when 1
        erase_in_line(1)
        (0...@cursor.row).each { |r| clear_row(r); @line_wrapped[r] = false; mark_dirty(r) }
      when 2
        (0...@rows).each { |r| clear_row(r); @line_wrapped[r] = false }
        dispose_placements!
        mark_all_dirty
      when 3
        @scrollback.clear
        @scrollback_wrapped.clear
      end
    end

    def erase_in_line(mode = 0)
      @pending_wrap = false
      mark_dirty(@cursor.row)
      case mode
      when 0
        (@cursor.col...@cols).each { |c| @grid[@cursor.row][c].reset! }
      when 1
        (0..@cursor.col).each { |c| @grid[@cursor.row][c].reset! }
      when 2
        clear_row(@cursor.row)
      end
    end

    def insert_lines(n = 1)
      @pending_wrap = false
      return unless @cursor.row >= @scroll_top && @cursor.row <= @scroll_bottom

      [n, scroll_region_height].min.times do
        @grid.insert(@cursor.row, Array.new(@cols) { Cell.new })
        @line_wrapped.insert(@cursor.row, false)
        @grid.delete_at(@scroll_bottom + 1)
        @line_wrapped.delete_at(@scroll_bottom + 1)
      end
      (@cursor.row..@scroll_bottom).each { |r| mark_dirty(r) }
    end

    def delete_lines(n = 1)
      @pending_wrap = false
      return unless @cursor.row >= @scroll_top && @cursor.row <= @scroll_bottom

      [n, scroll_region_height].min.times do
        @grid.delete_at(@cursor.row)
        @line_wrapped.delete_at(@cursor.row)
        @grid.insert(@scroll_bottom, Array.new(@cols) { Cell.new })
        @line_wrapped.insert(@scroll_bottom, false)
      end
      (@cursor.row..@scroll_bottom).each { |r| mark_dirty(r) }
    end

    def delete_chars(n = 1)
      @pending_wrap = false
      row = @grid[@cursor.row]
      [n, @cols - @cursor.col].min.times do
        row.delete_at(@cursor.col)
        row.push(Cell.new)
      end
      mark_dirty(@cursor.row)
    end

    def insert_chars(n = 1)
      @pending_wrap = false
      row = @grid[@cursor.row]
      [n, @cols - @cursor.col].min.times do
        row.pop
        row.insert(@cursor.col, Cell.new)
      end
      mark_dirty(@cursor.row)
    end

    def erase_chars(n = 1)
      n.times do |i|
        col = @cursor.col + i
        break if col >= @cols
        @grid[@cursor.row][col].reset!
      end
      mark_dirty(@cursor.row)
    end

    def scroll_up(n = 1)
      @pending_wrap = false
      n = [n, scroll_region_height].min
      n.times do
        if @scroll_top == 0
          row = @grid[@scroll_top]
          @scrollback << row.map { |cell| c = Cell.new; c.copy_from(cell); c.width = cell.width; c.multicell = cell.multicell; c }
          @scrollback_wrapped << @line_wrapped[@scroll_top]
          if @scrollback.size > self.class.scrollback_limit
            @scrollback.shift
            adjust_command_marks(-1)
            # Anything else holding absolute (scrollback + grid) row
            # numbers, the GUI's selection and search hits, moves too.
            @scrollback_shift_handler&.call(-1)
          end
          @scrollback_wrapped.shift if @scrollback_wrapped.size > self.class.scrollback_limit
        end
        @grid.delete_at(@scroll_top)
        @line_wrapped.delete_at(@scroll_top)
        @grid.insert(@scroll_bottom, Array.new(@cols) { Cell.new })
        @line_wrapped.insert(@scroll_bottom, false)
      end
      shift_placements(-n)
      (@scroll_top..@scroll_bottom).each { |r| mark_dirty(r) }
    end

    # Move every placement anchor by `delta` rows and drop entries
    # that have scrolled entirely off-screen. Called by scroll_up
    # so the placement list tracks the same visual shift the grid
    # rows just took.
    def shift_placements(delta)
      return if @placements.empty?
      @placements.each { |p| p[:anchor_row] += delta }
      dispose_placements! { |p| p[:anchor_row] + p[:cell_rows] <= 0 }
    end

    def scroll_down(n = 1)
      @pending_wrap = false
      [n, scroll_region_height].min.times do
        @grid.delete_at(@scroll_bottom)
        @line_wrapped.delete_at(@scroll_bottom)
        @grid.insert(@scroll_top, Array.new(@cols) { Cell.new })
        @line_wrapped.insert(@scroll_top, false)
      end
      (@scroll_top..@scroll_bottom).each { |r| mark_dirty(r) }
    end

    def set_scroll_region(top, bottom)
      top = clamp_row(top)
      bottom = clamp_row(bottom)
      # A region of fewer than two rows is ignored (xterm, DEC STD
      # 070); `\e[10;5r` used to leave scroll_up deleting row 9 and
      # inserting at row 4.
      return unless top < bottom
      @pending_wrap = false
      @scroll_top = top
      @scroll_bottom = bottom
      # Home: the region's top row when DECOM is on, else row 0.
      @cursor.row = @origin_mode ? @scroll_top : 0
      @cursor.col = 0
    end

    def set_graphics(params)
      params = [0] if params.empty?
      i = 0
      while i < params.length
        p = params[i]

        # Handle colon sub-parameter arrays (e.g. [38, 2, nil, R, G, B])
        if p.is_a?(Array)
          apply_sgr_subparams(p)
          i += 1
          next
        end

        case p
        when 0, nil
          # SGR 0 resets rendition, not the OSC 8 link in progress:
          # `\e]8;;url\a\e[0mtext` is still linked text.
          link = @attrs.hyperlink
          @attrs.reset!
          @attrs.hyperlink = link
        when 1
          @attrs.bold = true
        when 2
          @attrs.faint = true
        when 3
          @attrs.italic = true
        when 4
          @attrs.underline = true
        when 7
          @attrs.inverse = true
        when 5, 6
          @attrs.blink = true
        when 8
          @attrs.concealed = true
        when 9
          @attrs.strikethrough = true
        when 22
          @attrs.bold = false
          @attrs.faint = false
        when 23
          @attrs.italic = false
        when 24
          @attrs.underline = false
        when 27
          @attrs.inverse = false
        when 25
          @attrs.blink = false
        when 28
          @attrs.concealed = false
        when 29
          @attrs.strikethrough = false
        when 30..37
          @attrs.fg = p - 30
        when 38
          if params[i + 1] == 2 && params[i + 2] && params[i + 3] && params[i + 4]
            @attrs.fg = [params[i + 2], params[i + 3], params[i + 4]]
            i += 4
          elsif params[i + 1] == 5 && params[i + 2]
            @attrs.fg = params[i + 2]
            i += 2
          end
        when 39
          @attrs.fg = nil
        when 40..47
          @attrs.bg = p - 40
        when 48
          if params[i + 1] == 2 && params[i + 2] && params[i + 3] && params[i + 4]
            @attrs.bg = [params[i + 2], params[i + 3], params[i + 4]]
            i += 4
          elsif params[i + 1] == 5 && params[i + 2]
            @attrs.bg = params[i + 2]
            i += 2
          end
        when 49
          @attrs.bg = nil
        when 58
          # Underline colour, semicolon form (vim's built-in t_8u
          # sends `58;2;r;g;b`); the colon form is in apply_sgr_subparams.
          if params[i + 1] == 2 && params[i + 2] && params[i + 3] && params[i + 4]
            @attrs.underline_color = [params[i + 2], params[i + 3], params[i + 4]]
            i += 4
          elsif params[i + 1] == 5 && params[i + 2]
            @attrs.underline_color = params[i + 2]
            i += 2
          end
        when 59
          @attrs.underline_color = nil
        when 90..97
          @attrs.fg = p - 90 + 8
        when 100..107
          @attrs.bg = p - 100 + 8
        end
        i += 1
      end
    end

    def apply_sgr_subparams(sub)
      case sub[0]
      when 4
        # Underline style: 4:0=off, 4:1=single, 4:2=double, 4:3=curly, 4:4=dotted, 4:5=dashed
        style = sub[1] || 1
        if style == 0
          @attrs.underline = false
        else
          @attrs.underline = style
        end
      when 38
        # Foreground color with sub-parameters
        if sub[1] == 2
          # 38:2:cs:R:G:B or 38:2:R:G:B (cs = color space, often empty/omitted)
          r, g, b = extract_rgb_subparams(sub, 2)
          @attrs.fg = [r, g, b] if r && g && b
        elsif sub[1] == 5 && sub[2]
          @attrs.fg = sub[2]
        end
      when 48
        # Background color with sub-parameters
        if sub[1] == 2
          r, g, b = extract_rgb_subparams(sub, 2)
          @attrs.bg = [r, g, b] if r && g && b
        elsif sub[1] == 5 && sub[2]
          @attrs.bg = sub[2]
        end
      when 58
        # Underline color
        if sub[1] == 2
          r, g, b = extract_rgb_subparams(sub, 2)
          @attrs.underline_color = [r, g, b] if r && g && b
        elsif sub[1] == 5 && sub[2]
          @attrs.underline_color = sub[2]
        end
      when 59
        @attrs.underline_color = nil
      end
    end

    def save_cursor
      saved_attrs = Cell.new
      saved_attrs.copy_from(@attrs)
      @saved_cursor = {
        row: @cursor.row, col: @cursor.col,
        attrs: saved_attrs,
        origin_mode: @origin_mode,
        auto_wrap: @auto_wrap,
        charset_g0: @charset_g0,
        charset_g1: @charset_g1,
        active_charset: @active_charset,
        pending_wrap: @pending_wrap,
      }
    end

    def restore_cursor
      if @saved_cursor
        # The window may have shrunk since the save (vim saves at row
        # 45, the user resizes to 24 rows, then `\e[?1049l`), so the
        # saved position can point past the grid.
        @cursor.row = clamp_row(@saved_cursor[:row])
        @cursor.col = clamp_col(@saved_cursor[:col])
        @attrs.copy_from(@saved_cursor[:attrs])
        @origin_mode = @saved_cursor[:origin_mode]
        @auto_wrap = @saved_cursor[:auto_wrap]
        @charset_g0 = @saved_cursor[:charset_g0]
        @charset_g1 = @saved_cursor[:charset_g1]
        @active_charset = @saved_cursor[:active_charset]
        @pending_wrap = @saved_cursor[:pending_wrap] || false
      end
    end

    def application_cursor_keys?
      @application_cursor_keys
    end

    def application_cursor_keys=(val)
      @application_cursor_keys = val
    end

    def bracketed_paste_mode?
      @bracketed_paste_mode
    end

    def bracketed_paste_mode=(val)
      @bracketed_paste_mode = val
    end

    def focus_reporting?
      @focus_reporting
    end

    def focus_reporting=(val)
      @focus_reporting = val
    end

    def auto_wrap?
      @auto_wrap
    end

    def auto_wrap=(val)
      @auto_wrap = val
      @pending_wrap = false
    end

    attr_accessor :mouse_tracking, :mouse_encoding, :insert_mode, :active_charset, :application_keypad, :cursor_style, :bell, :single_shift, :sync_active
    # DECSET 1007 (alternate scroll): on the alternate screen with no
    # mouse tracking, wheel events become cursor-key presses so less,
    # man and the like page instead of the terminal scrolling history
    # that isn't visible. On by default, as in kitty and iTerm2.
    attr_writer :alternate_scroll

    # --- kitty keyboard protocol flag stacks ---
    # https://sw.kovidgoyal.net/kitty/keyboard-protocol/
    # Programs push the enhancements they want (CSI > flags u) and pop
    # them on exit; the main and alternate screens keep separate
    # stacks. Only the five bits the spec defines are kept.
    KEYBOARD_FLAGS_MASK = 0b11111
    KEYBOARD_STACK_LIMIT = 8

    def keyboard_flags
      keyboard_stack.last || 0
    end

    # xterm's modifyOtherKeys level (0..2), see ModifyOtherKeys.
    attr_reader :modify_other_keys

    def modify_other_keys=(level)
      @modify_other_keys = level.to_i.clamp(0, 2)
    end

    def push_keyboard_flags(flags)
      stack = keyboard_stack
      stack.shift if stack.size >= KEYBOARD_STACK_LIMIT
      stack.push(flags.to_i & KEYBOARD_FLAGS_MASK)
    end

    def pop_keyboard_flags(count = 1)
      keyboard_stack.pop([count.to_i, 1].max)
    end

    # Mode 1 replaces the current flags, 2 ors bits in, 3 clears them.
    # An empty stack is treated as holding 0, so a set there is a push
    # and a later pop undoes it.
    def set_keyboard_flags(flags, mode = 1)
      flags = flags.to_i & KEYBOARD_FLAGS_MASK
      current = keyboard_flags
      value = case mode
              when 2 then current | flags
              when 3 then current & ~flags
              else flags
              end
      stack = keyboard_stack
      if stack.empty?
        stack.push(value)
      else
        stack[-1] = value
      end
    end

    def alternate_scroll?
      @alternate_scroll.nil? ? true : @alternate_scroll
    end

    # xterm keeps ten; a program looping on `\e[22;0t` would otherwise
    # grow this without bound.
    TITLE_STACK_LIMIT = 10
    # Enough for every prompt a full scrollback can hold; marks that
    # scrolled out of history long ago are of no use.
    COMMAND_MARKS_LIMIT = 4096

    def push_title
      @title_stack.shift if @title_stack.size >= TITLE_STACK_LIMIT
      @title_stack.push(@title)
    end

    def pop_title
      @title = @title_stack.pop if @title_stack.any?
    end

    def mark_dirty(row)
      @dirty_rows << row
    end

    def mark_all_dirty
      @dirty_rows = Set.new((0...@rows).to_a)
    end

    def clear_dirty
      @dirty_rows = Set.new
    end

    def set_hyperlink(uri)
      @attrs.hyperlink = uri
    end

    # Write a sequence of styled prompt segments directly into the
    # cell grid, bypassing the ANSI SGR parser. Each segment is a
    # `{text:, fg:, bg:, bold:, italic:, underline:, inverse:}` Hash
    # (see `Rubish::REPL#prompt_segments`). Color values follow
    # rubish's encoding: nil = default, 0..255 = palette index,
    # `[:rgb, r, g, b]` = true color (translated to `[r, g, b]` for
    # this Screen's storage convention).
    #
    # Existing `@attrs` is snapshotted and restored so any in-flight
    # SGR state from prior parser-driven rendering is preserved.
    def put_styled_segments(segments)
      saved_fg        = @attrs.fg
      saved_bg        = @attrs.bg
      saved_bold      = @attrs.bold
      saved_italic    = @attrs.italic
      saved_underline = @attrs.underline
      saved_inverse   = @attrs.inverse
      begin
        segments.each do |seg|
          @attrs.fg        = translate_segment_color(seg[:fg])
          @attrs.bg        = translate_segment_color(seg[:bg])
          @attrs.bold      = !!seg[:bold]
          @attrs.italic    = !!seg[:italic]
          @attrs.underline = !!seg[:underline]
          @attrs.inverse   = !!seg[:inverse]
          (seg[:text] || '').each_char { |c| put_char(c) }
        end
      ensure
        @attrs.fg        = saved_fg
        @attrs.bg        = saved_bg
        @attrs.bold      = saved_bold
        @attrs.italic    = saved_italic
        @attrs.underline = saved_underline
        @attrs.inverse   = saved_inverse
      end
    end

    private def translate_segment_color(color)
      case color
      when nil       then nil
      when Integer   then color
      when Array
        # rubish exposes true color as [:rgb, r, g, b]; this Screen
        # stores it as [r, g, b].
        color.first == :rgb ? color[1..3] : color
      end
    end
    public

    # OSC 133 prompt boundary marker. `kind` is one of:
    #   :prompt_start  — OSC 133 ; A — beginning of a fresh prompt block
    #   :prompt_end    — OSC 133 ; B — end of prompt / start of input
    #   :command_start — OSC 133 ; C — start of command output
    #   :command_end   — OSC 133 ; D — end of command output (with optional exit code)
    #
    # Marks are stored as visual rows (scrollback rows + grid rows from 0).
    # `:prompt_start` opens a new mark; subsequent kinds populate it.
    def add_command_mark(mark)
      @command_marks.shift(@command_marks.size - COMMAND_MARKS_LIMIT + 1) if @command_marks.size >= COMMAND_MARKS_LIMIT
      @command_marks << mark
    end

    def osc133_mark(kind, exit_code: nil)
      row = @scrollback.size + @cursor.row
      case kind
      when :prompt_start
        @current_command_mark = {
          prompt_start: row, input_start: nil,
          output_start: nil, output_end: nil, exit_code: nil,
        }
        add_command_mark(@current_command_mark)
      when :prompt_end
        @current_command_mark ||= {prompt_start: row, input_start: nil,
                                   output_start: nil, output_end: nil, exit_code: nil}
        add_command_mark(@current_command_mark) unless @command_marks.last.equal?(@current_command_mark)
        @current_command_mark[:input_start] = row
      when :command_start
        return unless @current_command_mark
        @current_command_mark[:output_start] = row
      when :command_end
        return unless @current_command_mark
        @current_command_mark[:output_end] = row
        @current_command_mark[:exit_code] = exit_code
      end
    end

    # Extract the visible text of a command's output region. `mark` is
    # one of the entries from `@command_marks`. Rows that have scrolled
    # off the front of the scrollback are silently skipped — the text
    # is no longer recoverable. Returns "" when the mark is incomplete
    # (no :output_start or :output_end yet).
    def text_for_command_output(mark)
      return '' unless mark && mark[:output_start] && mark[:output_end]
      from = mark[:output_start]
      to   = mark[:output_end]
      return '' if to <= from
      sb_size = @scrollback.size
      lines = []
      (from...to).each do |abs_row|
        row = abs_row < 0 ? nil :
              abs_row < sb_size ? @scrollback[abs_row] :
              @grid[abs_row - sb_size]
        next unless row
        lines << row.map { |c| c.char || ' ' }.join.rstrip
      end
      lines.join("\n")
    end

    # Most recently completed command mark (D was emitted). nil if no
    # command has finished yet on this pane.
    def last_completed_command_mark
      @command_marks.reverse_each.find { |m| m[:output_end] }
    end

    # Attach the literal command text to the most recently opened mark.
    # The host calls this at submit time (between OSC 133 ;B and ;C)
    # so click-to-rerun can recover the command text from a clicked
    # prompt row long after submission.
    def set_current_command_text(text)
      return unless @current_command_mark
      @current_command_mark[:command_text] = text
    end

    # Find the command mark whose prompt+input region covers `abs_row`,
    # or nil if no mark covers that row. The region runs from
    # :prompt_start (inclusive) up to :output_start (exclusive). If a
    # command is still running and no :output_start has been recorded
    # yet, the region is taken as just :prompt_start itself (one row).
    def find_command_mark_at_row(abs_row)
      @command_marks.reverse_each.find do |m|
        next false unless m[:prompt_start]
        upper = m[:output_start] || (m[:prompt_start] + 1)
        abs_row >= m[:prompt_start] && abs_row < upper
      end
    end

    # Find the command mark whose *output* region covers `abs_row` and
    # return [start_row, end_row] (both inclusive) so callers like the
    # GUI's triple-click can highlight or copy that whole region. nil
    # if no completed mark covers the row.
    def output_region_for_row(abs_row)
      mark = @command_marks.reverse_each.find do |m|
        next false unless m[:output_start] && m[:output_end]
        abs_row >= m[:output_start] && abs_row < m[:output_end]
      end
      return nil unless mark
      [mark[:output_start], mark[:output_end] - 1]
    end

    # When scrollback shifts (oldest row dropped), every row index in
    # @command_marks moves by `delta` (typically -1). Marks that would
    # now point before the scrollback floor are dropped — their content
    # is no longer reachable.
    def adjust_command_marks(delta)
      return if @command_marks.empty?
      @command_marks.each do |m|
        m.each_key do |k|
          next if k == :exit_code
          v = m[k]
          m[k] = v + delta if v
        end
      end
      @command_marks.reject! { |m| m[:prompt_start] && m[:prompt_start] < 0 }
      if @current_command_mark && (@current_command_mark[:prompt_start] || 0) < 0
        @current_command_mark = nil
      end
    end

    # Whether the line at absolute row `abs_row` (scrollback first,
    # then the grid) continued onto the next one by soft wrap, so a
    # copy can rejoin it.
    def row_wrapped?(abs_row)
      if abs_row < @scrollback.size
        @scrollback_wrapped[abs_row] == true
      else
        @line_wrapped[abs_row - @scrollback.size] == true
      end
    end

    attr_accessor :scrollback_shift_handler
    attr_accessor :clipboard_handler, :palette_handler, :glyph_measurer,
                  :capture_handler, :notification_handler,
                  :display_info_handler, :open_window_handler,
                  :hide_pointer_handler, :show_pointer_handler

    def set_clipboard(text)
      @clipboard_handler&.call(:set, text)
    end

    def clipboard_content
      @clipboard_handler&.call(:get, nil)
    end

    def designate_charset(g, charset)
      case g
      when 0 then @charset_g0 = charset
      when 1 then @charset_g1 = charset
      when 2 then @charset_g2 = charset
      when 3 then @charset_g3 = charset
      end
    end

    def origin_mode?
      @origin_mode
    end

    def origin_mode=(val)
      @origin_mode = val
      @pending_wrap = false
      if val
        @cursor.row = @scroll_top
        @cursor.col = 0
      end
    end

    def using_alt_screen?
      @using_alt_screen
    end

    def switch_to_alt_screen
      return if @using_alt_screen

      @main_grid = @grid
      @main_line_wrapped = @line_wrapped
      @main_cursor = [@cursor.row, @cursor.col, @cursor.visible]
      @main_scroll_top = @scroll_top
      @main_scroll_bottom = @scroll_bottom
      @main_saved_cursor = @saved_cursor
      @main_scrollback = @scrollback
      @main_scrollback_wrapped = @scrollback_wrapped
      @main_rows = @rows
      @main_cols = @cols
      # Images belong to the screen they were placed on; without this
      # a kitty/iTerm2 image from the shell stayed drawn over vim.
      @main_placements = @placements
      @placements = []

      @grid = Array.new(@rows) { Array.new(@cols) { Cell.new } }
      @line_wrapped = Array.new(@rows, false)
      @cursor = Cursor.new
      @attrs = Cell.new
      @scroll_top = 0
      @scroll_bottom = @rows - 1
      @saved_cursor = nil
      @scrollback = []
      @scrollback_wrapped = []
      @pending_wrap = false
      @using_alt_screen = true
      mark_all_dirty
    end

    def switch_to_main_screen
      return unless @using_alt_screen

      # A TUI that died without popping must not leave its keyboard
      # flags for the next program that enters the alternate screen.
      @keyboard_stacks[:alt].clear

      current_rows = @rows
      current_cols = @cols

      @grid = @main_grid
      @line_wrapped = @main_line_wrapped
      @cursor = Cursor.new
      @cursor.row, @cursor.col, @cursor.visible = @main_cursor
      @scroll_top = @main_scroll_top
      @scroll_bottom = @main_scroll_bottom
      @saved_cursor = @main_saved_cursor
      @scrollback = @main_scrollback
      @scrollback_wrapped = @main_scrollback_wrapped
      @rows = @main_rows
      @cols = @main_cols
      @attrs = Cell.new
      dispose_placements!
      @placements = @main_placements || []
      @main_placements = nil

      @main_grid = nil
      @main_line_wrapped = nil
      @main_cursor = nil
      @main_scroll_top = nil
      @main_scroll_bottom = nil
      @main_saved_cursor = nil
      @main_scrollback = nil
      @main_scrollback_wrapped = nil
      @main_rows = nil
      @main_cols = nil
      @pending_wrap = false
      @using_alt_screen = false

      # If terminal was resized while in alt screen, adjust the restored main grid
      if current_rows != @rows || current_cols != @cols
        resize(current_rows, current_cols)
      end

      mark_all_dirty
    end

    def show_cursor
      @cursor.visible = true
    end

    def hide_cursor
      @cursor.visible = false
    end

    def to_text
      @grid.map { |row| row.map { |cell| cell.char }.join.rstrip }.join("\n").rstrip
    end

    def selected_text(sr, sc, er, ec)
      lines = []
      (sr..er).each do |r|
        from = (r == sr) ? sc : 0
        to = (r == er) ? ec : @cols - 1
        lines << @grid[r][from..to].map { |cell| cell.char }.join.rstrip
      end
      lines.join("\n")
    end

    def word_boundaries_at(row, col)
      return nil if row < 0 || row >= @rows || col < 0 || col >= @cols

      line = @grid[row]
      cls = char_class(line[col].char)

      start_col = col
      start_col -= 1 while start_col > 0 && char_class(line[start_col - 1].char) == cls

      end_col = col
      end_col += 1 while end_col < @cols - 1 && char_class(line[end_col + 1].char) == cls

      [start_col, end_col]
    end

    def soft_reset
      @attrs = Cell.new
      @cursor.visible = true
      @saved_cursor = nil
      @origin_mode = false
      @auto_wrap = true
      @insert_mode = false
      @application_cursor_keys = false
      @bracketed_paste_mode = false
      @focus_reporting = false
      @sync_active = false  # DEC private mode 2026 (synchronized output)
      @charset_g0 = :ascii
      @charset_g1 = :ascii
      @charset_g2 = :ascii
      @charset_g3 = :ascii
      @active_charset = 0
      @single_shift = nil
      @cursor_style = 0
      @tab_stops = default_tab_stops
      @scroll_top = 0
      @scroll_bottom = @rows - 1
      @pending_wrap = false
    end

    def decaln
      @grid.each do |row|
        row.each do |cell|
          cell.reset!
          cell.char = 'E'
        end
      end
      @cursor.row = 0
      @cursor.col = 0
      @pending_wrap = false
      mark_all_dirty
    end

    # RIS (`ESC c`): everything DECSTR resets, plus the modes a crashed
    # TUI typically leaves behind. `reset(1)` after such a crash used
    # to keep mouse reporting, synchronized output (so the view never
    # repainted again), the alternate screen and the keypad modes.
    def reset
      switch_to_main_screen
      soft_reset
      @cursor = Cursor.new
      @grid = Array.new(@rows) { Array.new(@cols) { Cell.new } }
      @line_wrapped = Array.new(@rows, false)
      @scrollback = []
      @scrollback_wrapped = []
      @mouse_tracking = :off
      @mouse_encoding = :default
      @application_keypad = false
      @keyboard_stacks.each_value(&:clear)
      @modify_other_keys = 0
      @title_stack.clear
      @command_marks.clear
      @bg_fills.clear
      @background = nil
      dispose_placements!
      mark_all_dirty
    end

    def resize(new_rows, new_cols)
      old_cols = @cols
      @rows = new_rows
      @cols = new_cols

      if new_cols != old_cols
        reflow(new_rows, new_cols, old_cols)
      else
        # Only row count changed — simple add/remove
        if new_rows > @grid.size
          (new_rows - @grid.size).times do
            @grid.push(Array.new(new_cols) { Cell.new })
            @line_wrapped.push(false)
          end
        elsif new_rows < @grid.size
          @grid.slice!(new_rows..)
          @line_wrapped.slice!(new_rows..)
        end
      end

      @scroll_top = 0
      @scroll_bottom = new_rows - 1
      @cursor.row = clamp_row(@cursor.row)
      @cursor.col = clamp_col(@cursor.col)
      @pending_wrap = false
    end

    private

    def keyboard_stack
      @keyboard_stacks[@using_alt_screen ? :alt : :main]
    end

    # R, G, B from a colon-form truecolour SGR: [38, 2, R, G, B] (five
    # elements) or [38, 2, cs, R, G, B] with a colour-space id that is
    # usually empty (nil). Anything shorter yields nils.
    def extract_rgb_subparams(sub, _type_idx = nil)
      rest = sub[2..] || []
      if rest.length >= 4
        rest[1, 3]
      elsif rest.length == 3
        rest
      else
        [nil, nil, nil]
      end
    end

    def reflow(new_rows, new_cols, old_cols)
      # Convert cursor to absolute position (scrollback + grid row index)
      cursor_abs = @scrollback.size + @cursor.row

      # Merge scrollback and grid into logical lines
      all_rows = @scrollback + @grid
      all_wrapped = @scrollback_wrapped + @line_wrapped

      logical_lines = []
      i = 0
      while i < all_rows.size
        line = all_rows[i].dup
        while i < all_rows.size - 1 && all_wrapped[i]
          i += 1
          line.concat(all_rows[i])
        end
        logical_lines << line
        i += 1
      end

      # Re-wrap logical lines to new width
      new_all_rows = []
      new_all_wrapped = []
      cursor_new_abs = nil

      # Track cursor: find which logical line row cursor_abs falls in
      logical_row_start = 0
      logical_lines.each do |line|
        # Count how many original rows this logical line spanned
        span = 1
        temp = logical_row_start
        while temp < all_wrapped.size - 1 && all_wrapped[temp]
          span += 1
          temp += 1
        end

        # Strip trailing blank cells
        content_len = line.size
        while content_len > 0 && line[content_len - 1].char == ' ' && line[content_len - 1].fg.nil? && line[content_len - 1].bg.nil? && !line[content_len - 1].bold && !line[content_len - 1].underline && !line[content_len - 1].inverse
          content_len -= 1
        end

        if content_len == 0
          new_all_rows << Array.new(new_cols) { Cell.new }
          new_all_wrapped << false
          if cursor_abs >= logical_row_start && cursor_abs < logical_row_start + span
            cursor_new_abs = new_all_rows.size - 1
          end
        else
          col = 0
          row_cells = []
          line[0...content_len].each do |cell|
            if col + [cell.width, 1].max > new_cols
              # Pad remaining
              while row_cells.size < new_cols
                row_cells << Cell.new
              end
              new_all_rows << row_cells
              new_all_wrapped << true
              row_cells = []
              col = 0
            end
            row_cells << cell
            col += [cell.width, 1].max
          end
          # Pad last row
          while row_cells.size < new_cols
            row_cells << Cell.new
          end
          new_all_rows << row_cells
          new_all_wrapped << false

          if cursor_abs >= logical_row_start && cursor_abs < logical_row_start + span && cursor_new_abs.nil?
            # Place cursor on the last physical row of this logical line
            cursor_new_abs = new_all_rows.size - 1
          end
        end

        logical_row_start += span
      end

      cursor_new_abs ||= [new_all_rows.size - 1, 0].max

      # Split into scrollback and visible grid
      # The visible grid should have new_rows rows; excess goes to scrollback
      if new_all_rows.size <= new_rows
        @scrollback = []
        @scrollback_wrapped = []
        @grid = new_all_rows
        @line_wrapped = new_all_wrapped
        # Pad to fill screen
        while @grid.size < new_rows
          @grid.push(Array.new(new_cols) { Cell.new })
          @line_wrapped.push(false)
        end
        @cursor.row = [cursor_new_abs, new_rows - 1].min
      else
        split = new_all_rows.size - new_rows
        # Ensure cursor is visible
        if cursor_new_abs < split
          split = cursor_new_abs
        end
        @scrollback = new_all_rows[0...split]
        @scrollback_wrapped = new_all_wrapped[0...split]
        @grid = new_all_rows[split..]
        @line_wrapped = new_all_wrapped[split..]
        # Trim or pad grid to exactly new_rows
        while @grid.size < new_rows
          @grid.push(Array.new(new_cols) { Cell.new })
          @line_wrapped.push(false)
        end
        if @grid.size > new_rows
          # Push excess to scrollback
          excess = @grid.size - new_rows
          @scrollback.concat(@grid.slice!(0, excess))
          @scrollback_wrapped.concat(@line_wrapped.slice!(0, excess))
        end
        @cursor.row = cursor_new_abs - split
        @cursor.row = @cursor.row.clamp(0, new_rows - 1)
      end

      # Trim scrollback to limit
      while @scrollback.size > self.class.scrollback_limit
        @scrollback.shift
        @scrollback_wrapped.shift
      end

      @cursor.col = [@cursor.col, new_cols - 1].min
    end

    def default_tab_stops
      (8...@cols).step(8).to_a
    end

    def clamp_row(row)
      [[row, 0].max, @rows - 1].min
    end

    def scroll_region_height
      @scroll_bottom - @scroll_top + 1
    end

    def clamp_col(col)
      [[col, 0].max, @cols - 1].min
    end

    def clear_row(r)
      @grid[r].each(&:reset!)
    end

    def char_class(c)
      if c =~ /\s/
        :space
      elsif c =~ /\w/
        :word
      else
        :other
      end
    end

    def place_multicell_block(text, mc_cols, mc_rows, scale, frac_n, frac_d, valign, halign, family = nil, flip_h = false, flip_v = false)
      # Discard if block is larger than screen
      return if mc_cols > @cols || mc_rows > @rows

      # Wrap if it doesn't fit on current line. A single `line_feed` is
      # fine for single-row content but lands the wrapped placement
      # INSIDE a previous multi-row multicell's vertical claim — e.g. a
      # wrapped h1 segment after a scale-4 plain-text segment ends up
      # at row + 1 instead of row + 4, overlapping the title text. Scan
      # the current row for the tallest multicell anchor and `line_feed`
      # enough times to clear it, so the wrapped placement starts
      # cleanly on the row past the previous content's vertical extent.
      if @cursor.col + mc_cols > @cols
        max_extent = 1
        base_row = @cursor.row
        @cols.times do |col|
          cell = @grid[base_row][col]
          if cell.multicell.is_a?(Hash)
            max_extent = [max_extent, cell.multicell[:rows]].max
          end
        end
        @cursor.col = 0
        max_extent.times { line_feed }
      end

      # Scroll if block doesn't fit vertically from cursor
      while @cursor.row + mc_rows > @rows
        scroll_up(1)
        @cursor.row = [@cursor.row - 1, 0].max
      end

      anchor_row = @cursor.row
      anchor_col = @cursor.col

      # Erase any existing multicells in the block area. `partial: true`
      # tells erase_multicell_at to only clear individual `:cont` cells
      # when they belong to an anchor on a *different* row — adjacent-row
      # placements (e.g. two `<at>` blocks at y=13 and y=14, scale 2)
      # then only claim the cells they overlap, leaving the upper
      # anchor alive to keep painting its full glyph rect.
      mc_rows.times do |dr|
        mc_cols.times do |dc|
          erase_multicell_at(anchor_row + dr, anchor_col + dc, partial: true)
        end
      end

      # Set anchor cell
      anchor = @grid[anchor_row][anchor_col]
      anchor.copy_from(@attrs)
      anchor.char = text
      anchor.width = 1
      anchor.multicell = {
        cols: mc_cols, rows: mc_rows, scale: scale,
        frac_n: frac_n, frac_d: frac_d, valign: valign, halign: halign,
        family: family, flip_h: flip_h, flip_v: flip_v,
      }

      # Mark continuation cells
      mc_rows.times do |dr|
        mc_cols.times do |dc|
          next if dr == 0 && dc == 0
          cont = @grid[anchor_row + dr][anchor_col + dc]
          cont.reset!
          cont.multicell = :cont
        end
      end

      # Push every occupied row into @dirty_rows so the GUI's per-row
      # invalidation picks up the placement. Without this, a paint tick
      # that fires between two multicell placements (e.g. the title
      # finished, the body just starting) would invalidate the title
      # rows (dirtied via earlier put_char / clear) but leave the body
      # rows un-dirty and unpainted — the "occasional incomplete
      # rendering" symptom on slide transitions.
      mc_rows.times { |dr| mark_dirty(anchor_row + dr) }

      @cursor.col += mc_cols
    end

    def erase_multicell_at(row, col, partial: false)
      cell = @grid[row][col]
      return unless cell.multicell

      if cell.multicell.is_a?(Hash)
        # This is the anchor — erase the whole block
        mc = cell.multicell
        mc[:rows].times do |dr|
          mc[:cols].times do |dc|
            @grid[row + dr][col + dc].reset!
          end
        end
      elsif cell.multicell == :cont
        if partial
          # The new placement is only claiming a continuation cell of
          # an older multicell. If the older anchor sits on a different
          # row from the cell being claimed, leave the anchor and its
          # other continuations alive — the GUI will keep painting the
          # old multicell's full glyph rect, and the new placement's
          # own drawAtPoint will overdraw the pixels it owns. Without
          # this, an `<at y=14>` placed under an `<at y=13>` at scale 2
          # would nuke the entire upper string, since cells on row 14
          # are `:cont` of the upper string's anchor at row 13.
          #
          # If the anchor IS on the same row (lateral overlap inside
          # one row), the new placement is genuinely replacing the
          # old, so we fall through to the full-erase trace below.
          ar_ac = find_multicell_anchor(row, col)
          if ar_ac && ar_ac[0] != row
            cell.reset!
            return
          end
        end
        # Find the anchor by scanning up and left
        find_multicell_anchor(row, col)&.then do |ar, ac|
          erase_multicell_at(ar, ac)
        end
      end
    end

    def find_multicell_anchor(row, col)
      # Scan backwards to find the anchor cell
      (row).downto(0) do |r|
        start_col = (r == row) ? col : @cols - 1
        start_col.downto(0) do |c|
          cell = @grid[r][c]
          if cell.multicell.is_a?(Hash)
            mc = cell.multicell
            # Check if (row, col) falls within this anchor's block
            if row < r + mc[:rows] && col >= c && col < c + mc[:cols]
              return [r, c]
            end
          end
        end
      end
      nil
    end

    def combining?(c)
      cp = c.ord
      return false if cp < 0x0300
      (cp >= 0x0300 && cp <= 0x036F) ||   # Combining Diacritical Marks
      (cp >= 0x0483 && cp <= 0x0489) ||   # Cyrillic combining marks
      (cp >= 0x0591 && cp <= 0x05BD) ||   # Hebrew combining marks
      cp == 0x05BF ||
      (cp >= 0x05C1 && cp <= 0x05C2) ||
      (cp >= 0x05C4 && cp <= 0x05C5) ||
      cp == 0x05C7 ||
      (cp >= 0x0610 && cp <= 0x061A) ||   # Arabic combining marks
      (cp >= 0x064B && cp <= 0x065F) ||
      cp == 0x0670 ||
      (cp >= 0x06D6 && cp <= 0x06DC) ||
      (cp >= 0x06DF && cp <= 0x06E4) ||
      (cp >= 0x06E7 && cp <= 0x06E8) ||
      (cp >= 0x06EA && cp <= 0x06ED) ||
      cp == 0x0711 ||
      (cp >= 0x0730 && cp <= 0x074A) ||   # Syriac
      (cp >= 0x07A6 && cp <= 0x07B0) ||   # Thaana
      (cp >= 0x0816 && cp <= 0x0819) ||   # Samaritan
      (cp >= 0x081B && cp <= 0x0823) ||
      (cp >= 0x0825 && cp <= 0x0827) ||
      (cp >= 0x0829 && cp <= 0x082D) ||
      (cp >= 0x0859 && cp <= 0x085B) ||   # Mandaic
      (cp >= 0x0900 && cp <= 0x0903) ||   # Devanagari
      (cp >= 0x093A && cp <= 0x094F) ||
      (cp >= 0x0951 && cp <= 0x0957) ||
      (cp >= 0x0962 && cp <= 0x0963) ||
      (cp >= 0x0981 && cp <= 0x0983) ||   # Bengali
      cp == 0x09BC || cp == 0x09CD ||
      (cp >= 0x09BE && cp <= 0x09C4) ||
      (cp >= 0x0A01 && cp <= 0x0A03) ||   # Gurmukhi
      (cp >= 0x0A3C && cp <= 0x0A51) ||
      (cp >= 0x0B01 && cp <= 0x0B03) ||   # Oriya
      (cp >= 0x0B3C && cp <= 0x0B57) ||
      (cp >= 0x0BBE && cp <= 0x0BCD) ||   # Tamil
      (cp >= 0x0C00 && cp <= 0x0C04) ||   # Telugu
      (cp >= 0x0C3E && cp <= 0x0C56) ||
      (cp >= 0x0C81 && cp <= 0x0C83) ||   # Kannada
      (cp >= 0x0CBC && cp <= 0x0CD6) ||
      (cp >= 0x0D00 && cp <= 0x0D03) ||   # Malayalam
      (cp >= 0x0D3B && cp <= 0x0D4D) ||
      (cp >= 0x0D57 && cp <= 0x0D57) ||
      (cp >= 0x0DCA && cp <= 0x0DDF) ||   # Sinhala
      (cp >= 0x0E31 && cp <= 0x0E3A) ||   # Thai
      (cp >= 0x0E47 && cp <= 0x0E4E) ||
      (cp >= 0x0EB1 && cp <= 0x0EBC) ||   # Lao
      (cp >= 0x0EC8 && cp <= 0x0ECD) ||
      (cp >= 0x0F18 && cp <= 0x0F19) ||   # Tibetan
      cp == 0x0F35 || cp == 0x0F37 || cp == 0x0F39 ||
      (cp >= 0x0F3E && cp <= 0x0F3F) ||
      (cp >= 0x0F71 && cp <= 0x0F84) ||
      (cp >= 0x0F86 && cp <= 0x0F87) ||
      (cp >= 0x0F8D && cp <= 0x0FBC) ||
      cp == 0x0FC6 ||
      (cp >= 0x1000 && cp <= 0x1059) && c =~ /\p{M}/ ||  # Myanmar (selective)
      (cp >= 0x135D && cp <= 0x135F) ||   # Ethiopic
      (cp >= 0x1712 && cp <= 0x1714) ||   # Tagalog
      (cp >= 0x1732 && cp <= 0x1734) ||   # Hanunoo
      (cp >= 0x17B4 && cp <= 0x17D3) ||   # Khmer
      cp == 0x17DD ||
      (cp >= 0x180B && cp <= 0x180D) ||   # Mongolian
      cp == 0x180F ||
      (cp >= 0x1885 && cp <= 0x1886) ||
      cp == 0x18A9 ||
      (cp >= 0x1920 && cp <= 0x193B) ||   # Limbu/Tai Le
      (cp >= 0x1A17 && cp <= 0x1A1B) ||   # Buginese
      (cp >= 0x1A55 && cp <= 0x1A7F) ||   # Tai Tham
      (cp >= 0x1AB0 && cp <= 0x1ACE) ||   # Combining Diacritical Marks Extended
      (cp >= 0x1B00 && cp <= 0x1B04) ||   # Balinese
      (cp >= 0x1B34 && cp <= 0x1B44) ||
      (cp >= 0x1B6B && cp <= 0x1B73) ||
      (cp >= 0x1B80 && cp <= 0x1B82) ||   # Sundanese
      (cp >= 0x1BA1 && cp <= 0x1BAD) ||
      (cp >= 0x1BE6 && cp <= 0x1BF3) ||   # Batak
      (cp >= 0x1C24 && cp <= 0x1C37) ||   # Lepcha
      (cp >= 0x1CD0 && cp <= 0x1CF9) ||   # Vedic Extensions
      (cp >= 0x1DC0 && cp <= 0x1DFF) ||   # Combining Diacritical Marks Supplement
      (cp >= 0x20D0 && cp <= 0x20FF) ||   # Combining Diacritical Marks for Symbols
      (cp >= 0xFE00 && cp <= 0xFE0F) ||   # Variation Selectors
      (cp >= 0xFE20 && cp <= 0xFE2F) ||   # Combining Half Marks
      (cp >= 0x101FD && cp <= 0x101FD) || # Phaistos Disc
      (cp >= 0x102E0 && cp <= 0x102E0) ||
      (cp >= 0x10376 && cp <= 0x1037A) ||
      (cp >= 0x10A01 && cp <= 0x10A0F) ||
      (cp >= 0x10A38 && cp <= 0x10A3F) ||
      (cp >= 0x11000 && cp <= 0x1104D) && c =~ /\p{M}/ ||  # Brahmi etc (selective)
      (cp >= 0x1D165 && cp <= 0x1D1AD) || # Musical Symbols combining
      (cp >= 0x1D242 && cp <= 0x1D244) ||
      (cp >= 0xE0100 && cp <= 0xE01EF)    # Variation Selectors Supplement
    end

    def char_width(c)
      cp = c.ord
      return 2 if (cp >= 0x1100 && cp <= 0x115F) ||   # Hangul Jamo
                  cp == 0x2329 || cp == 0x232A ||       # angle brackets
                  (cp >= 0x2E80 && cp <= 0x303E) ||     # CJK Radicals..CJK Symbols
                  (cp >= 0x3040 && cp <= 0x33BF) ||     # Hiragana..CJK Compat
                  (cp >= 0x3400 && cp <= 0x4DBF) ||     # CJK Unified Ext A
                  (cp >= 0x4E00 && cp <= 0xA4CF) ||     # CJK Unified..Yi
                  (cp >= 0xA960 && cp <= 0xA97C) ||     # Hangul Jamo Extended-A
                  (cp >= 0xAC00 && cp <= 0xD7A3) ||     # Hangul Syllables
                  (cp >= 0xF900 && cp <= 0xFAFF) ||     # CJK Compat Ideographs
                  (cp >= 0xFE10 && cp <= 0xFE6F) ||     # Vertical forms..CJK Compat Forms
                  (cp >= 0xFF01 && cp <= 0xFF60) ||     # Fullwidth Forms
                  (cp >= 0xFFE0 && cp <= 0xFFE6) ||     # Fullwidth Signs
                  (cp >= 0x1F000 && cp <= 0x1FBFF) ||   # Emoji & symbols
                  (cp >= 0x20000 && cp <= 0x3FFFF)      # CJK Unified Ext B-G
      1
    end
  end
end
