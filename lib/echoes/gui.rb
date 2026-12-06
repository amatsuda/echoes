# frozen_string_literal: true

require 'pty'
require 'shellwords'
require 'socket'
require 'uri'
require 'json'
require 'fileutils'
require_relative 'animation_ticker'
require_relative 'kitty_graphics'   # the placement disposer uses its image bookkeeping

module Echoes
  class GUI
    CRASH_LOG = File.join(Dir.home, '.local', 'share', 'echoes', 'crash.log')

    def log_crash(exception, context: nil)
      dir = File.dirname(CRASH_LOG)
      Dir.mkdir(dir) unless Dir.exist?(dir)
      File.open(CRASH_LOG, 'a') do |f|
        f.puts "--- #{Time.now} ---"
        f.puts "Context: #{context}" if context
        f.puts "#{exception.class}: #{exception.message}"
        exception.backtrace&.each { |line| f.puts "  #{line}" }
        f.puts
      end
      STDERR.puts "echoes: #{exception.class}: #{exception.message} (logged to #{CRASH_LOG})"
    rescue # log_crash itself must never raise
    end

    def initialize(command: Echoes.config.shell, rows: Echoes.config.rows, cols: Echoes.config.cols, font_size: nil)
      # Advertise ourselves the way other terminals do (iTerm2,
      # WezTerm, Ghostty, …). Child shells and any program they
      # spawn inherit these via the normal env-inheritance path.
      ENV['TERM_PROGRAM']         = 'Echoes'
      ENV['TERM_PROGRAM_VERSION'] = Echoes::VERSION
      # Pin ECHOES_RUBY to the absolute interpreter path Echoes itself
      # is running on. The rubish launcher (and similar wrappers) honor
      # this as an explicit interpreter override, so when it's set
      # they exec that binary directly and skip the rbenv `ruby` shim
      # — which would otherwise re-export RBENV_VERSION into the
      # child's environment, defeating the .ruby-version lookup we
      # want descendants to be able to do per cwd. Don't clobber an
      # explicit user override.
      require 'rbconfig'
      ENV['ECHOES_RUBY'] ||= RbConfig.ruby
      @rows = rows
      @cols = cols
      # Persisted font size wins over the config default; both wrappers
      # gracefully fall through if NSUserDefaults isn't reachable.
      @font_size = font_size || Preferences.fetch_double(:font_size, default: Echoes.config.font_size)
      @command = command
      @tabs = []
      @active_tab = 0
      @active_profile = Echoes.config.default_profile
      @colors = build_color_table
      @default_fg = make_color(*@active_profile.foreground)
      @default_bg = make_color(*@active_profile.background)
      @tab_bg = make_color(0.15, 0.15, 0.15)
      @tab_fg_active   = make_color(0.95, 0.95, 0.95)
      @tab_fg_inactive = make_color(0.55, 0.55, 0.55)
      @selection_color = make_color(*@active_profile.selection_color)
      @cursor_ns_color = make_color(*@active_profile.cursor_color)
      @inactive_pane_cursor_color = make_color(0.5, 0.5, 0.5, 0.3)
      @search_match_color = make_color(0.6, 0.5, 0.0)
      @search_current_color = make_color(0.8, 0.6, 0.0)
      @selection_anchor = nil
      @selection_end = nil
      @selection_word_anchor = nil
      @drag_start_tab_index = nil
      @drag_start_point = nil
      @drag_insertion_index = nil
      @last_cursor_row = nil
      @auto_scroll_direction = nil
      @auto_scroll_col = nil
      @font_cache = {}
      @rgb_color_cache = {}
      @nsstring_cache = {}
      @cursor_blink_on = true
      @cursor_blink_counter = 0
      @search_mode = false
      @search_query = +""
      @search_matches = []
      @search_index = -1
      @search_regex_mode = false
      @search_case_insensitive = false
      @bell_flash = 0
      @marked_text = nil
      @current_event = nil
      @pane_divider_color = make_color(*Echoes.config.pane_divider_color)
      @active_pane_border_color = make_color(*Echoes.config.active_pane_border_color)
      @copy_mode_cursor_color = make_color(*Echoes.config.copy_mode_cursor_color)
      @window_states = []
      @view_to_ws = {}
    end

    def run
      setup_app
      create_view_class
      # Each window owns its own retained NSFont set so Cmd+/-
      # in one doesn't release fonts another is still using.
      # create_fonts runs inside open_new_window (and any other
      # new-window path) rather than once globally here.
      open_new_window
      setup_timer
      start_app
    end

    def create_tab(editor_file: nil)
      cwd = self.class.pane_local_cwd(current_tab&.active_pane)
      tab = Tab.new(command: @command, rows: @rows, cols: @cols, cwd: cwd,
                    embedded: embedded_mode?, editor_file: editor_file)
      tab.title = editor_file ? File.basename(editor_file) : "Tab #{@tabs.size + 1}"
      tab.panes.each { |pane| wire_screen_handlers(pane) }
      # Insert next to the current tab (Cmd+T from the middle of
      # the tab bar lands the new tab immediately to the right of
      # the active one, not at the far end) — matches Safari /
      # Chrome / iTerm2 muscle memory.
      if @tabs.empty?
        @tabs << tab
        @active_tab = 0
      else
        insert_at = @active_tab + 1
        @tabs.insert(insert_at, tab)
        @active_tab = insert_at
      end
      reflow_to_current_view_size
    end

    # Convert the active pane's OSC 7 `current_directory` URI into a local
    # filesystem path, or return nil if it isn't a usable local path
    # (missing, malformed, points at a remote host, or doesn't exist).
    def self.pane_local_cwd(pane)
      uri_str = pane&.screen&.current_directory
      cwd_from_osc7_uri(uri_str)
    end

    def self.cwd_from_osc7_uri(uri_str)
      Pane.cwd_from_osc7_uri(uri_str)
    end

    def close_tab(index)
      return if index < 0 || index >= @tabs.size
      return unless confirm_discard_unsaved?(@tabs[index].panes)

      @tabs[index].close
      @tabs.delete_at(index)

      if @tabs.empty?
        close_current_window
        return
      end

      @active_tab = @active_tab.clamp(0, @tabs.size - 1)
      reflow_to_current_view_size
    end

    def current_tab
      @tabs[@active_tab]
    end

    # --- Tab drag-and-drop pure-state helpers ---
    #
    # All three live here (as opposed to inside the AppKit closures)
    # so they're testable without standing up a real NSView. The
    # closures call into these; the AppKit half stays a thin wrapper.

    # Insertion index 0..num_tabs for a cursor at view-x. Splits each
    # tab in half: cursor in the left half of tab i → insert before i;
    # right half → insert before i+1. Clamped at both ends.
    def compute_drop_index(x, tab_w, num_tabs)
      return 0 if num_tabs <= 0 || tab_w <= 0
      ((x + tab_w / 2.0) / tab_w).to_i.clamp(0, num_tabs)
    end

    # Splice a tab between window-state hashes. Updates the destination
    # window's :active_tab to land on the dropped tab. For same-array
    # moves, treats dst==src and dst==src+1 as no-ops (both yield no
    # movement). Returns true on a real move, false on a no-op.
    def transfer_tab(src_ws, src_index, dst_ws, dst_index)
      same = src_ws.equal?(dst_ws)
      return false if same && (dst_index == src_index || dst_index == src_index + 1)
      src_tabs = src_ws[:tabs]
      return false if src_index < 0 || src_index >= src_tabs.size

      tab = src_tabs.delete_at(src_index)
      # Same-array: removal shifts later positions down by 1.
      dst_index -= 1 if same && src_index < dst_index

      dst_tabs = dst_ws[:tabs]
      dst_index = dst_index.clamp(0, dst_tabs.size)
      dst_tabs.insert(dst_index, tab)

      dst_ws[:active_tab] = dst_index
      unless same
        # Source window's active tab should stay in bounds.
        src_ws[:active_tab] = src_ws[:active_tab].clamp(0, [src_tabs.size - 1, 0].max)
      end
      true
    end

    # Token format on the pasteboard for tab drag. Single-process app,
    # so identity = view pointer + tab index at the time the drag
    # started. Decoded into integer pair or nil for malformed input.
    def encode_tab_drag_token(view_ptr, tab_index)
      "#{view_ptr}:#{tab_index}"
    end

    def decode_tab_drag_token(str)
      return nil if str.nil? || str.empty?
      parts = str.split(':')
      return nil unless parts.size == 2
      vp = Integer(parts[0], 10) rescue nil
      ti = Integer(parts[1], 10) rescue nil
      return nil if vp.nil? || ti.nil? || ti < 0
      [vp, ti]
    end

    # Switch to a tab by 1-based slot number (Cmd+N shortcuts).
    # n=1..8 maps to that tab index; n=9 maps to the LAST tab
    # regardless of count, matching Safari / Chrome / iTerm2 /
    # Ghostty. Returns true when the active tab actually changed
    # (the caller redraws on true), false when the request was a
    # no-op — target out of range or already active.
    def select_tab(n)
      target = (n == 9) ? @tabs.size - 1 : n - 1
      return false if target < 0 || target >= @tabs.size
      return false if target == @active_tab
      @active_tab = target
      true
    end

    # Phase 1 launch flag for the in-process Rubish embedding. Setting
    # ECHOES_EMBED=1 in the environment routes new Tab/Pane creation
    # through Echoes::EmbeddedShell instead of PTY.spawn.
    def embedded_mode?
      ENV['ECHOES_EMBED'] == '1'
    end

    def activate_for_view(view_ptr)
      ws = @view_to_ws[view_ptr.to_i]
      return unless ws
      save_window_state
      load_window_state(ws)
    end

    # NSWindowWillCloseNotification: the user clicked the red button
    # (Cmd+W goes through close_tab instead). Close the window's tabs
    # so their children get SIGHUP, then drop the window state the
    # same way close_tab does when its last tab goes.
    def window_will_close(view_ptr)
      ws = @view_to_ws[view_ptr.to_i]
      return unless ws
      activate_for_view(view_ptr)
      @tabs.each(&:close)
      @tabs = []
      @closing_from_appkit = true
      close_current_window
    ensure
      @closing_from_appkit = false
    end

    private def save_window_state
      return unless @window
      ws = @view_to_ws[@view.to_i]
      return unless ws
      ws[:nswindow] = @window
      ws[:nsview] = @view
      ws[:tabs] = @tabs
      ws[:active_tab] = @active_tab
      ws[:search_mode] = @search_mode
      ws[:search_query] = @search_query
      ws[:search_matches] = @search_matches
      ws[:search_index] = @search_index
      ws[:bell_flash] = @bell_flash
      ws[:marked_text] = @marked_text
      ws[:current_event] = @current_event
      ws[:selection_anchor] = @selection_anchor
      ws[:selection_end] = @selection_end
      ws[:selection_word_anchor] = @selection_word_anchor
      ws[:search_regex_mode] = @search_regex_mode
      ws[:search_case_insensitive] = @search_case_insensitive
      ws[:drag_start_tab_index] = @drag_start_tab_index
      ws[:drag_start_point] = @drag_start_point
      ws[:drag_insertion_index] = @drag_insertion_index
      ws[:last_cursor_row] = @last_cursor_row
      ws[:auto_scroll_direction] = @auto_scroll_direction
      ws[:auto_scroll_col] = @auto_scroll_col
      ws[:rows] = @rows
      ws[:cols] = @cols
      ws[:focused] = @window_focused
      # Font + derived cell metrics are per-window so Cmd+/- zooms
      # the active window only, leaving other Echoes windows alone.
      ws[:font_size] = @font_size
      ws[:font] = @font
      ws[:bold_font] = @bold_font
      ws[:tab_font] = @tab_font
      ws[:cell_width] = @cell_width
      ws[:cell_height] = @cell_height
      ws[:font_default_line_height] = @font_default_line_height
      ws[:font_default_ascender] = @font_default_ascender
      ws[:font_default_family] = @font_default_family
      ws[:tab_font_line_height] = @tab_font_line_height
      ws[:font_cache] = @font_cache
      ws[:italic_font_cache] = @italic_font_cache
      ws[:font_y_offset_cache] = @font_y_offset_cache
    end

    private def load_window_state(ws)
      @window = ws[:nswindow]
      @view = ws[:nsview]
      @tabs = ws[:tabs]
      @active_tab = ws[:active_tab]
      @search_mode = ws[:search_mode]
      @search_query = ws[:search_query]
      @search_matches = ws[:search_matches]
      @search_index = ws[:search_index]
      @bell_flash = ws[:bell_flash]
      @marked_text = ws[:marked_text]
      @current_event = ws[:current_event]
      @selection_anchor = ws[:selection_anchor]
      @selection_end = ws[:selection_end]
      @selection_word_anchor = ws[:selection_word_anchor]
      @search_regex_mode = ws[:search_regex_mode] || false
      @search_case_insensitive = ws[:search_case_insensitive] || false
      @drag_start_tab_index = ws[:drag_start_tab_index]
      @drag_start_point     = ws[:drag_start_point]
      @drag_insertion_index = ws[:drag_insertion_index]
      @last_cursor_row      = ws[:last_cursor_row]
      @auto_scroll_direction = ws[:auto_scroll_direction]
      @auto_scroll_col       = ws[:auto_scroll_col]
      @rows = ws[:rows]
      @cols = ws[:cols]
      @window_focused = ws.fetch(:focused, true)
      # Per-window font + cell metrics. ws.fetch with the current
      # ivar as the default keeps things safe if a freshly-built
      # window state hasn't gone through its first save yet (which
      # in practice doesn't happen — build_window_around_tabs calls
      # save_window_state before any load — but the defensive fetch
      # is cheap and avoids nil cascades if that invariant slips).
      @font_size = ws.fetch(:font_size, @font_size)
      @font      = ws.fetch(:font, @font)
      @bold_font = ws.fetch(:bold_font, @bold_font)
      @tab_font  = ws.fetch(:tab_font, @tab_font)
      @cell_width  = ws.fetch(:cell_width, @cell_width)
      @cell_height = ws.fetch(:cell_height, @cell_height)
      @font_default_line_height = ws.fetch(:font_default_line_height, @font_default_line_height)
      @font_default_ascender    = ws.fetch(:font_default_ascender, @font_default_ascender)
      @font_default_family      = ws.fetch(:font_default_family, @font_default_family)
      @tab_font_line_height     = ws.fetch(:tab_font_line_height, @tab_font_line_height)
      @font_cache          = ws.fetch(:font_cache, @font_cache)
      @italic_font_cache   = ws.fetch(:italic_font_cache, @italic_font_cache)
      @font_y_offset_cache = ws.fetch(:font_y_offset_cache, @font_y_offset_cache)
    end

    # Drop the +1 each window's lifecycle held on @font / @bold_font /
    # @tab_font and on any cached fonts that path retained at fetch
    # time. Called from close_current_window — must run before the
    # ws hash gets unhooked so we can still pull the pointers off it.
    private def release_window_fonts(ws)
      ObjC.release(ws[:font])      if ws[:font]
      ObjC.release(ws[:bold_font]) if ws[:bold_font]
      ObjC.release(ws[:tab_font])  if ws[:tab_font]
      ws[:font_cache]&.each_value { |f| ObjC.release(f) }
      ws[:italic_font_cache]&.each_value { |f| ObjC.release(f) }
    end

    private def close_current_window
      closing_view = @view
      ws = @view_to_ws[closing_view.to_i]
      # Release this window's per-window font retains so the NSFont
      # objects can deallocate when no other window references them.
      # NSFont is uniqued by AppKit, so other open windows holding
      # their own retains on the same instance are unaffected.
      release_window_fonts(ws) if ws
      @view_to_ws.delete(closing_view.to_i)
      @window_states.delete(ws)
      nc = ObjC::MSG_PTR.call(ObjC.cls('NSNotificationCenter'), ObjC.sel('defaultCenter'))
      ObjC::MSG_VOID_1.call(nc, ObjC.sel('removeObserver:'), closing_view)
      # Windows are created with releasedWhenClosed NO, so closing
      # them is ours to finish: close (a no-op when AppKit is already
      # closing it from the red button, since the observer is gone)
      # and drop the alloc/init reference. orderOut: alone kept every
      # closed window and its view alive for the life of the app.
      ObjC::MSG_VOID.call(@window, ObjC.sel('close')) unless @closing_from_appkit
      ObjC.release(@window)

      if @window_states.empty?
        ObjC::MSG_VOID_1.call(@app, ObjC.sel('terminate:'), Fiddle::Pointer.new(0))
        return
      end

      load_window_state(@window_states.last)

      # If the timer targeted the closed view, retarget it
      if @timer && closing_view.to_i == @timer_view_id
        ObjC::MSG_VOID.call(@timer, ObjC.sel('invalidate'))
        @timer_view_id = @view.to_i
        @timer = ObjC::MSG_PTR_D_P_P_P_I.call(
          ObjC.cls('NSTimer'),
          ObjC.sel('scheduledTimerWithTimeInterval:target:selector:userInfo:repeats:'),
          1.0 / 60.0, @view, ObjC.sel('timerFired:'),
          Fiddle::Pointer.new(0), 1
        )
      end
    end

    def tab_bar_height
      @tabs.size > 1 ? @cell_height : 0.0
    end

    def grid_y_offset
      Echoes.config.tab_position == :bottom ? 0.0 : tab_bar_height
    end

    def tab_bar_y
      Echoes.config.tab_position == :bottom ? @cell_height * @rows : 0.0
    end

    # The process is a `ruby`, so without help it shows up as "ruby"
    # in ps/top and, when launched as `exe/echoes` rather than through
    # Echoes.app, in Activity Monitor, the Dock and Cmd+Tab too.
    # setproctitle covers ps (and leaves $0 alone, which rubish uses to
    # locate itself); the LaunchServices display name covers the GUI
    # side. _LSSetApplicationInformationItem is private but long-stable
    # (Chromium names its helper processes with it), so a failure only
    # leaves the old name.
    private def set_process_name(name)
      Process.setproctitle(name)
      ls = Fiddle.dlopen('/System/Library/Frameworks/CoreServices.framework/CoreServices')
      get_asn = Fiddle::Function.new(ls['_LSGetCurrentApplicationASN'], [], Fiddle::TYPE_VOIDP)
      set_item = Fiddle::Function.new(ls['_LSSetApplicationInformationItem'],
                                      [Fiddle::TYPE_INT, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP,
                                       Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP], Fiddle::TYPE_INT)
      display_name_key = Fiddle::Pointer.new(ls['_kLSDisplayNameKey']).ptr
      asn = get_asn.call
      # -2 = kLSDefaultSessionID
      set_item.call(-2, asn, display_name_key, ObjC.nsstring(name), nil) unless asn.null?
    rescue Fiddle::DLError
    end

    def setup_app
      @app = ObjC::MSG_PTR.call(ObjC.cls('NSApplication'), ObjC.sel('sharedApplication'))
      ObjC::MSG_VOID_I.call(@app, ObjC.sel('setActivationPolicy:'), 0)
      set_process_name('Echoes')
      disable_press_and_hold
      # Disable native NSWindow tabbing so Cmd+N always spawns a real
      # new window. Default macOS behavior in fullscreen is to fold
      # additional NSWindows into the same OS-level tabbed window —
      # but Echoes already has its own tab abstraction (with its own
      # tab bar and @tabs array per window), so that promotion creates
      # a phantom OS tab the Echoes side has no record of, leaving a
      # second clickable tab that switches to nothing.
      ObjC::MSG_VOID_I.call(ObjC.cls('NSWindow'), ObjC.sel('setAllowsAutomaticWindowTabbing:'), 0)
      setup_menu_bar
    end

    # macOS's "Press and Hold" feature (ApplePressAndHoldEnabled,
    # default ON) routes every Latin letter through a state machine
    # that waits to see if the user is summoning the accent popup
    # — for vowels and a handful of consonants it shows variants
    # (à á â ä …), for the rest (B, F, J, M, P, Q, V, X — letters
    # with no diacritical variants in the US English layout) it
    # just silently suppresses key-repeat. Terminal users want
    # auto-repeat on every letter, so we register a defaults
    # override scoped to this process: AppKit sees the value on
    # the next keyDown and falls back to plain auto-repeat.
    def disable_press_and_hold
      std = ObjC::MSG_PTR.call(ObjC.cls('NSUserDefaults'), ObjC.sel('standardUserDefaults'))
      dict = ObjC.nsdict({
        ObjC.nsstring('ApplePressAndHoldEnabled') => ObjC.nsnumber_int(0),
      })
      ObjC::MSG_VOID_1.call(std, ObjC.sel('registerDefaults:'), dict)
    end

    def setup_menu_bar
      main_menu = create_menu('')

      # Application menu
      app_menu = create_menu('Echoes')
      add_menu_item(app_menu, "About Echoes", 'showAbout:', '')
      add_separator(app_menu)
      add_menu_item(app_menu, "Hide Echoes", 'hide:', 'h')
      add_menu_item(app_menu, "Hide Others", 'hideOtherApplications:', '')
      add_menu_item(app_menu, "Show All", 'unhideAllApplications:', '')
      add_separator(app_menu)
      add_menu_item(app_menu, "Quit Echoes", 'terminate:', 'q')
      add_submenu(main_menu, app_menu, 'Echoes')

      # Edit menu
      edit_menu = create_menu('Edit')
      add_menu_item(edit_menu, "Copy", 'copy:', 'c')
      add_menu_item(edit_menu, "Paste", 'paste:', 'v')
      add_menu_item(edit_menu, "Select All", 'selectAll:', 'a')
      add_submenu(main_menu, edit_menu, 'Edit')

      # View menu
      view_menu = create_menu('View')
      add_menu_item(view_menu, "Bigger", 'increaseFontSize:', '=', bind: :increase_font_size)
      add_menu_item(view_menu, "Bigger", 'increaseFontSize:', '+', bind: :increase_font_size_plus)
      add_menu_item(view_menu, "Smaller", 'decreaseFontSize:', '-', bind: :decrease_font_size)
      add_menu_item(view_menu, "Reset Font Size", 'resetFontSize:', '0', bind: :reset_font_size)
      add_separator(view_menu)
      add_menu_item(view_menu, "Find", 'toggleFind:', 'f', bind: :toggle_find)
      add_menu_item(view_menu, "Find Next", 'findNext:', 'g', bind: :find_next)
      add_menu_item(view_menu, "Find Previous", 'findPrevious:', 'g',
                    modifiers: ObjC::NSEventModifierFlagCommand | ObjC::NSEventModifierFlagShift,
                    bind: :find_previous)
      add_separator(view_menu)
      add_menu_item(view_menu, "Hide Mouse Pointer", 'togglePointer:', 'p',
                    modifiers: ObjC::NSEventModifierFlagCommand | ObjC::NSEventModifierFlagShift,
                    bind: :toggle_pointer)
      build_profiles_submenu(view_menu)
      add_submenu(main_menu, view_menu, 'View')

      # Window menu
      window_menu = create_menu('Window')
      add_menu_item(window_menu, "Minimize", 'miniaturize:', 'm')
      add_menu_item(window_menu, "Zoom", 'zoom:', '')
      add_menu_item(window_menu, "Enter Full Screen", 'toggleFullScreen:', 'f',
                    modifiers: ObjC::NSEventModifierFlagCommand | ObjC::NSEventModifierFlagControl)
      add_separator(window_menu)
      add_menu_item(window_menu, "Show Previous Tab", 'showPreviousTab:', '{',
                    modifiers: ObjC::NSEventModifierFlagCommand | ObjC::NSEventModifierFlagShift,
                    bind: :show_previous_tab)
      add_menu_item(window_menu, "Show Next Tab", 'showNextTab:', '}',
                    modifiers: ObjC::NSEventModifierFlagCommand | ObjC::NSEventModifierFlagShift,
                    bind: :show_next_tab)
      # Cmd+1..8 jump to that tab index; Cmd+9 goes to the last tab.
      (1..9).each do |n|
        title = (n == 9) ? "Show Last Tab" : "Show Tab #{n}"
        add_menu_item(window_menu, title, "selectTab#{n}:", n.to_s,
                      bind: :"select_tab_#{n}")
      end
      add_separator(window_menu)
      add_menu_item(window_menu, "Select Next Pane", 'selectNextPane:', ']', bind: :select_next_pane)
      add_menu_item(window_menu, "Select Previous Pane", 'selectPreviousPane:', '[', bind: :select_previous_pane)
      add_separator(window_menu)
      add_menu_item(window_menu, "Toggle Copy Mode", 'toggleCopyMode:', 'c',
                    modifiers: ObjC::NSEventModifierFlagCommand | ObjC::NSEventModifierFlagShift,
                    bind: :toggle_copy_mode)
      add_separator(window_menu)
      # Register the menu as NSApplication's "windows menu"; AppKit
      # auto-populates it with one item per NSWindow (using the window's
      # title) and handles activation when an item is selected.
      ObjC::MSG_VOID_1.call(@app, ObjC.sel('setWindowsMenu:'), window_menu)
      add_submenu(main_menu, window_menu, 'Window')

      # Shell menu
      shell_menu = create_menu('Shell')
      add_menu_item(shell_menu, "New Window", 'newWindow:', 'n', bind: :new_window)
      add_menu_item(shell_menu, "New Tab", 'newTab:', 't', bind: :new_tab)
      add_menu_item(shell_menu, "Close Tab", 'closeTab:', 'w', bind: :close_tab)
      add_separator(shell_menu)
      add_menu_item(shell_menu, "Edit File…", 'editFile:', 'e',
                    modifiers: ObjC::NSEventModifierFlagCommand | ObjC::NSEventModifierFlagShift,
                    bind: :edit_file)
      add_separator(shell_menu)
      add_menu_item(shell_menu, "Split Right", 'splitRight:', 'd', bind: :split_right)
      add_menu_item(shell_menu, "Split Down", 'splitDown:', 'd',
                    modifiers: ObjC::NSEventModifierFlagCommand | ObjC::NSEventModifierFlagShift,
                    bind: :split_down)
      add_menu_item(shell_menu, "Close Pane", 'closePane:', 'w',
                    modifiers: ObjC::NSEventModifierFlagCommand | ObjC::NSEventModifierFlagShift,
                    bind: :close_pane)
      add_submenu(main_menu, shell_menu, 'Shell')

      ObjC::MSG_VOID_1.call(@app, ObjC.sel('setMainMenu:'), main_menu)
    end

    private def create_menu(title)
      m = ObjC::MSG_PTR.call(ObjC.cls('NSMenu'), ObjC.sel('alloc'))
      ObjC::MSG_PTR_1.call(m, ObjC.sel('initWithTitle:'), ObjC.nsstring(title))
    end

    private def add_menu_item(menu, title, selector, key, modifiers: ObjC::NSEventModifierFlagCommand, bind: nil)
      # When `bind:` is given, allow `~/.config/echoes/echoes.conf`
      # to override the default shortcut via `keybind "…", :sym`.
      # The override fully replaces both the key and the modifier
      # bits — an override of `""` (or `nil`) disables the
      # shortcut entirely (menu item stays, no keyboard binding).
      if bind && (over = Echoes.config.keybind_for(bind))
        key = over[:key].to_s
        modifiers = over[:modifiers]
      end

      item = ObjC::MSG_PTR.call(ObjC.cls('NSMenuItem'), ObjC.sel('alloc'))
      item = ObjC::MSG_PTR_3.call(item, ObjC.sel('initWithTitle:action:keyEquivalent:'),
        ObjC.nsstring(title), selector.empty? ? Fiddle::Pointer.new(0) : ObjC.sel(selector), ObjC.nsstring(key))
      if modifiers != ObjC::NSEventModifierFlagCommand && !key.empty?
        ObjC::MSG_VOID_L.call(item, ObjC.sel('setKeyEquivalentModifierMask:'), modifiers)
      end
      ObjC::MSG_VOID_1.call(menu, ObjC.sel('addItem:'), item)
      item
    end

    private def add_separator(menu)
      sep = ObjC::MSG_PTR.call(ObjC.cls('NSMenuItem'), ObjC.sel('separatorItem'))
      ObjC::MSG_VOID_1.call(menu, ObjC.sel('addItem:'), sep)
    end

    # Generate `applyProfile_<i>:` selector entries — one per
    # declared profile — for the view-class selector dict. The
    # closures already exist in @profile_closures keyed by name;
    # this just gives them stable selector strings AppKit can
    # dispatch by index. `profile_selector_for` returns the matching
    # selector string for a given profile name so the menu builder
    # can wire the right one to each menu item.
    private def profile_selectors
      out = {}
      Echoes.config.all_profiles.each_key.with_index do |pname, i|
        out[profile_selector_for(pname)] = ['v@:@', @profile_closures[pname]]
      end
      out
    end

    private def profile_selector_for(name)
      i = Echoes.config.all_profiles.keys.index(name)
      "applyProfile_#{i}:"
    end

    # Add a "Profile" submenu to `view_menu` listing the synthesized
    # "Default" plus every user-declared profile. Always rendered so
    # the feature is discoverable even with an empty config.
    private def build_profiles_submenu(view_menu)
      profiles = Echoes.config.all_profiles
      return if profiles.empty?
      add_separator(view_menu)
      submenu = create_menu('Profile')
      profiles.each_key do |pname|
        add_menu_item(submenu, pname, profile_selector_for(pname), '')
      end
      add_submenu(view_menu, submenu, 'Profile')
    end

    private def add_submenu(parent, submenu, title)
      item = ObjC::MSG_PTR.call(ObjC.cls('NSMenuItem'), ObjC.sel('alloc'))
      item = ObjC::MSG_PTR_3.call(item, ObjC.sel('initWithTitle:action:keyEquivalent:'),
        ObjC.nsstring(title), Fiddle::Pointer.new(0), ObjC.nsstring(''))
      ObjC::MSG_VOID_1.call(item, ObjC.sel('setSubmenu:'), submenu)
      ObjC::MSG_VOID_1.call(parent, ObjC.sel('addItem:'), item)
    end

    def create_fonts
      @font = ObjC.retain(create_nsfont(@font_size))
      @bold_font = ObjC.retain(create_bold_nsfont(@font))
      @tab_font = ObjC.retain(create_nsfont(tab_font_size))
      # Each window owns its own caches — clearing the ivars here
      # leaves whatever the previous window captured via
      # save_window_state intact under ws_prev[...]. The previous
      # caches are still reachable through that window's state.
      @font_cache = {}
      @italic_font_cache = {}
      @font_y_offset_cache = {}
      update_cell_metrics
    end

    # Tab labels render in a smaller font than the cell grid so long
    # titles read comfortably even when the bar's split across many
    # narrow tabs. Scales with the user's font_size so the bar stays
    # proportional at any zoom.
    def tab_font_size
      [(@font_size * 0.85).round(1), 9.0].max
    end

    def create_view_class
      gui = self

      @draw_rect_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP,
         Fiddle::TYPE_DOUBLE, Fiddle::TYPE_DOUBLE, Fiddle::TYPE_DOUBLE, Fiddle::TYPE_DOUBLE]
      ) do |_self, _cmd, x, y, w, h|
        gui.activate_for_view(_self); gui.draw_rect(y, y + h)
      rescue => e
        gui.log_crash(e, context: 'draw_rect')
      end

      @key_down_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, event|
        gui.activate_for_view(_self); gui.key_down(event)
      rescue => e
        gui.log_crash(e, context: 'key_down')
      end

      @key_up_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, event|
        gui.key_up(event)
      rescue => e
        gui.log_crash(e, context: 'key_up')
      end

      @flags_changed_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, event|
        gui.flags_changed(event)
      rescue => e
        gui.log_crash(e, context: 'flags_changed')
      end

      @accepts_fr_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_INT,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) { |_self, _cmd| 1 }

      @timer_fired_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, _timer|
        gui.timer_fired
      rescue => e
        gui.log_crash(e, context: 'timer_fired')
      end

      @is_flipped_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_INT,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) { |_self, _cmd| 1 }

      # AppKit calls this when it (re)builds cursor rects for the
      # view — on key-window changes, view-resize, and explicit
      # `[window invalidateCursorRectsForView:view]` calls. Register
      # an I-beam over the entire content area so the mouse cursor
      # turns into a text-selection bar when hovering over the grid.
      @reset_cursor_rects_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd|
        ibeam = ObjC::MSG_PTR.call(ObjC.cls('NSCursor'), ObjC.sel('IBeamCursor'))
        w = (@cell_width || 8.0)  * ((@cols || 80) + 1)
        h = (@cell_height || 16.0) * ((@rows || 24) + 1) + tab_bar_height
        ObjC::MSG_VOID_RECT_1.call(_self, ObjC.sel('addCursorRect:cursor:'),
                                   0.0, 0.0, w, h, ibeam)
      rescue => e
        gui.log_crash(e, context: 'resetCursorRects')
      end

      @scroll_wheel_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, event|
        gui.activate_for_view(_self); gui.scroll_wheel(event)
      rescue => e
        gui.log_crash(e, context: 'scroll_wheel')
      end

      @mouse_down_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, event|
        gui.activate_for_view(_self); gui.mouse_down(event)
      rescue => e
        gui.log_crash(e, context: 'mouse_down')
      end

      @mouse_dragged_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, event|
        gui.activate_for_view(_self); gui.mouse_dragged(event)
      rescue => e
        gui.log_crash(e, context: 'mouse_dragged')
      end

      @mouse_moved_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, event|
        gui.activate_for_view(_self); gui.mouse_moved(event)
      rescue => e
        gui.log_crash(e, context: 'mouse_moved')
      end

      @mouse_up_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, event|
        gui.activate_for_view(_self); gui.mouse_up(event)
      rescue => e
        gui.log_crash(e, context: 'mouse_up')
      end

      @right_mouse_down_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, event|
        gui.activate_for_view(_self); gui.right_mouse_down(event)
      rescue => e
        gui.log_crash(e, context: 'right_mouse_down')
      end

      @right_mouse_dragged_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, event|
        gui.activate_for_view(_self); gui.right_mouse_dragged(event)
      rescue => e
        gui.log_crash(e, context: 'right_mouse_dragged')
      end

      @right_mouse_up_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, event|
        gui.activate_for_view(_self); gui.right_mouse_up(event)
      rescue => e
        gui.log_crash(e, context: 'right_mouse_up')
      end

      @other_mouse_down_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, event|
        gui.activate_for_view(_self); gui.other_mouse_down(event)
      rescue => e
        gui.log_crash(e, context: 'other_mouse_down')
      end

      @other_mouse_dragged_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, event|
        gui.activate_for_view(_self); gui.other_mouse_dragged(event)
      rescue => e
        gui.log_crash(e, context: 'other_mouse_dragged')
      end

      @other_mouse_up_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, event|
        gui.activate_for_view(_self); gui.other_mouse_up(event)
      rescue => e
        gui.log_crash(e, context: 'other_mouse_up')
      end

      @perform_key_equiv_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_INT,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) { |_self, _cmd, event| gui.activate_for_view(_self); gui.perform_key_equivalent(event) }

      # Get NSView's original setFrameSize: IMP so we can call super
      nsview_cls = ObjC.cls('NSView')
      super_imp = ObjC::GetMethodImpl.call(nsview_cls, ObjC.sel('setFrameSize:'))
      @super_set_frame_size = Fiddle::Function.new(super_imp, [ObjC::P, ObjC::P, ObjC::D, ObjC::D], ObjC::V)

      @set_frame_size_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_DOUBLE, Fiddle::TYPE_DOUBLE]
      ) do |_self, _cmd, w, h|
        @super_set_frame_size.call(_self, _cmd, w, h)
        gui.activate_for_view(_self)
        gui.handle_resize(w, h)
      rescue => e
        gui.log_crash(e, context: 'set_frame_size')
      end

      # NSTextInputClient protocol closures for IME support
      @insert_text_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_LONG, Fiddle::TYPE_LONG]
      ) do |_self, _cmd, text, _rep_loc, _rep_len|
        gui.activate_for_view(_self); gui.ime_insert_text(text)
      rescue => e
        gui.log_crash(e, context: 'insert_text')
      end

      @insert_text_simple_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, text|
        gui.activate_for_view(_self); gui.ime_insert_text(text)
      rescue => e
        gui.log_crash(e, context: 'insert_text_simple')
      end

      @do_command_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, _selector|
        gui.activate_for_view(_self); gui.ime_do_command
      rescue => e
        gui.log_crash(e, context: 'do_command')
      end

      @set_marked_text_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP,
         Fiddle::TYPE_LONG, Fiddle::TYPE_LONG, Fiddle::TYPE_LONG, Fiddle::TYPE_LONG]
      ) do |_self, _cmd, text, sel_loc, sel_len, _rep_loc, _rep_len|
        gui.activate_for_view(_self); gui.ime_set_marked_text(text, sel_loc, sel_len)
      rescue => e
        gui.log_crash(e, context: 'set_marked_text')
      end

      @unmark_text_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd|
        gui.activate_for_view(_self); gui.ime_unmark_text
      rescue => e
        gui.log_crash(e, context: 'unmark_text')
      end

      @has_marked_text_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_INT,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) { |_self, _cmd| gui.ime_has_marked_text }

      @valid_attrs_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOIDP,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) { |_self, _cmd| ObjC::MSG_PTR.call(ObjC.cls('NSArray'), ObjC.sel('array')) }

      @attr_substring_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOIDP,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_LONG, Fiddle::TYPE_LONG, Fiddle::TYPE_VOIDP]
      ) { |_self, _cmd, _loc, _len, _actual| Fiddle::Pointer.new(0) }

      # firstRectForCharacterRange:actualRange: returns NSRect (4
      # doubles). Fiddle::Closure has no way to return a struct, so
      # we can't implement it directly — a TYPE_DOUBLE closure only
      # writes one of the four NSRect fields to v0 and leaves the
      # rest as register garbage, which makes the IME candidate
      # window appear off-screen or get suppressed entirely.
      #
      # Forward it through methodSignatureForSelector: + forward-
      # Invocation: instead — NSInvocation.setReturnValue: handles
      # the struct ABI for us. We just write 4 doubles into a buffer
      # and hand the pointer to AppKit. The wiring lives in
      # @method_sig_closure / @forward_inv_closure below.
      @method_sig_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOIDP,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, sel|
        gui.method_signature_for_selector(_self, sel)
      rescue => e
        gui.log_crash(e, context: 'methodSignatureForSelector')
        Fiddle::Pointer.new(0)
      end

      @forward_inv_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, inv|
        gui.forward_invocation(_self, inv)
      rescue => e
        gui.log_crash(e, context: 'forwardInvocation')
      end

      # respondsToSelector: needs to claim YES for the forwarded
      # selector — AppKit's IME code checks before calling, and
      # the runtime's default class_respondsToSelector returns NO
      # for selectors we don't implement directly (only forward).
      @responds_to_sel_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_CHAR,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) { |_self, _cmd, sel| gui.responds_to_selector?(_self, sel) }

      @char_index_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_LONG,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_DOUBLE, Fiddle::TYPE_DOUBLE]
      ) { |_self, _cmd, _x, _y| 0x7FFFFFFFFFFFFFFF } # NSNotFound

      menu_action = proc { |action_block|
        Fiddle::Closure::BlockCaller.new(
          Fiddle::TYPE_VOID,
          [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
        ) do |_self, _cmd, _sender|
          gui.activate_for_view(_self); action_block.call
        rescue => e
          gui.log_crash(e, context: 'menu_action')
        end
      }

      @show_about_closure = menu_action.call(-> { show_about_panel })

      # One closure per declared profile, indexed by name. The
      # menu builder later wires each into its own
      # `applyProfile_<n>:` selector so AppKit can deliver the
      # right one without us having to dispatch by event payload.
      @profile_closures = {}
      Echoes.config.all_profiles.each_key do |pname|
        @profile_closures[pname] = menu_action.call(-> { apply_profile(pname) })
      end
      @new_window_closure = menu_action.call(-> { open_new_window })
      @new_tab_closure = menu_action.call(-> {
        create_tab
        ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
      })
      @edit_file_closure = menu_action.call(-> {
        path = prompt_for_file_to_edit
        if path
          create_tab(editor_file: path)
          ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
        end
      })
      @close_tab_closure = menu_action.call(-> {
        close_tab(@active_tab)
        ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
      })
      @copy_closure = menu_action.call(-> { copy_to_clipboard })
      @paste_closure = menu_action.call(-> { paste_from_clipboard })
      @select_all_closure = menu_action.call(-> { select_all })
      @increase_font_closure = menu_action.call(-> { update_font(@font_size + 1.0) })
      @decrease_font_closure = menu_action.call(-> { update_font(@font_size - 1.0) if @font_size > 4.0 })
      @reset_font_closure = menu_action.call(-> {
        Preferences.delete(:font_size)
        update_font(Echoes.config.font_size, persist: false)
      })
      @toggle_find_closure = menu_action.call(-> {
        toggle_search
        ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
      })
      @find_next_closure = menu_action.call(-> {
        if @search_mode && !@search_matches.empty?
          search_next
          ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
        end
      })
      @find_prev_closure = menu_action.call(-> {
        if @search_mode && !@search_matches.empty?
          search_prev
          ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
        end
      })
      @prev_tab_closure = menu_action.call(-> {
        @active_tab = (@active_tab - 1) % @tabs.size
        ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
      })
      @next_tab_closure = menu_action.call(-> {
        @active_tab = (@active_tab + 1) % @tabs.size
        ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
      })
      # Cmd+1..8 → tabs 1..8; Cmd+9 → last tab (whichever it is) —
      # matches Safari, Chrome, iTerm2, Ghostty. The indexing /
      # bounds / no-op logic lives in select_tab so it's testable
      # without standing up the closure + menu machinery.
      @select_tab_closures = (1..9).map do |n|
        menu_action.call(-> {
          ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1) if select_tab(n)
        })
      end
      @split_right_closure = menu_action.call(-> {
        tab = current_tab
        new_pane = tab.split_vertical
        wire_screen_handlers(new_pane)
        ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
      })
      @split_down_closure = menu_action.call(-> {
        tab = current_tab
        new_pane = tab.split_horizontal
        wire_screen_handlers(new_pane)
        ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
      })
      @close_pane_closure = menu_action.call(-> {
        tab = current_tab
        if tab.pane_tree.single_pane?
          close_tab(@active_tab)
        elsif confirm_discard_unsaved?([tab.active_pane])
          tab.close_active_pane
        end
        ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
      })
      @select_next_pane_closure = menu_action.call(-> {
        current_tab.next_pane
        ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
      })
      @select_prev_pane_closure = menu_action.call(-> {
        current_tab.prev_pane
        ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
      })
      # NSMenu items dispatched from the tab-completion popup. Unlike the
      # main-menu actions, the completion picker needs the sender so we
      # can read its tag (= candidate index); menu_action's no-arg
      # convention isn't a fit, so wire it manually.
      @completion_picked_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, sender|
        gui.activate_for_view(_self); gui.completion_picked(sender)
      rescue => e
        gui.log_crash(e, context: 'completionPicked')
      end

      @toggle_pointer_closure = menu_action.call(-> {
        # NSCursor's hide/unhide are reference-counted; track state so
        # repeated invocations toggle cleanly. We don't use
        # `setHiddenUntilMouseMoves:` because the user wants explicit
        # control (mouse-move shouldn't undo a deliberate hide).
        if @pointer_hidden
          ObjC::MSG_VOID.call(ObjC.cls('NSCursor'), ObjC.sel('unhide'))
          @pointer_hidden = false
        else
          ObjC::MSG_VOID.call(ObjC.cls('NSCursor'), ObjC.sel('hide'))
          @pointer_hidden = true
        end
      })

      @toggle_copy_mode_closure = menu_action.call(-> {
        pane = current_tab.active_pane
        if pane.copy_mode&.active
          pane.copy_mode.exit
          pane.copy_mode = nil
        else
          pane.copy_mode = CopyMode.new(pane.screen)
          pane.copy_mode.enter
        end
        ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
      })

      @dragging_entered_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_LONG,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, sender|
        gui.activate_for_view(_self); gui.update_drag_target(sender)
      rescue => e
        gui.log_crash(e, context: 'draggingEntered')
        1  # fall back to NSDragOperationCopy so file-URL drops still work
      end

      @dragging_updated_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_LONG,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, sender|
        gui.activate_for_view(_self); gui.update_drag_target(sender)
      rescue => e
        gui.log_crash(e, context: 'draggingUpdated')
        1
      end

      @dragging_exited_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, _sender|
        gui.activate_for_view(_self); gui.clear_drag_target
      rescue => e
        gui.log_crash(e, context: 'draggingExited')
      end

      @dragging_session_source_op_mask_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_LONG,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_LONG]
      ) { |_self, _cmd, _session, _ctx| ObjC::NSDragOperationMove }

      @dragging_session_ended_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP,
         Fiddle::TYPE_DOUBLE, Fiddle::TYPE_DOUBLE, Fiddle::TYPE_LONG]
      ) do |_self, _cmd, _session, screen_x, screen_y, operation|
        gui.tab_drag_ended(_self, screen_x, screen_y, operation)
      rescue => e
        gui.log_crash(e, context: 'draggingSessionEnded')
      end

      @perform_drag_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_INT,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, sender|
        gui.activate_for_view(_self); gui.perform_drag_operation(sender) ? 1 : 0
      rescue => e
        gui.log_crash(e, context: 'performDragOperation')
        0
      end

      @focus_gained_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) { |_self, _cmd, _notification| gui.activate_for_view(_self); gui.window_focus_changed(true) }

      @focus_lost_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) { |_self, _cmd, _notification| gui.activate_for_view(_self); gui.window_focus_changed(false) }

      @window_will_close_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_VOID,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) { |_self, _cmd, _notification| gui.window_will_close(_self) }

      # The view doubles as the window's delegate so the red button
      # can be refused (unsaved buffer, running process).
      @window_should_close_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_CHAR,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, _sender|
        gui.window_should_close(_self) ? 1 : 0
      rescue => e
        gui.log_crash(e, context: 'windowShouldClose')
        1
      end

      # NSApplication delegate: Cmd+Q goes through
      # applicationShouldTerminate: (NSTerminateCancel = 0, Now = 1).
      @app_should_terminate_closure = Fiddle::Closure::BlockCaller.new(
        Fiddle::TYPE_LONG,
        [Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP, Fiddle::TYPE_VOIDP]
      ) do |_self, _cmd, _app|
        gui.application_should_terminate? ? 1 : 0
      rescue => e
        gui.log_crash(e, context: 'applicationShouldTerminate')
        1
      end
      app_delegate_class = ObjC.define_class('EchoesAppDelegate', 'NSObject', {
        'applicationShouldTerminate:' => ['L@:@', @app_should_terminate_closure],
      })
      @app_delegate = ObjC::MSG_PTR.call(ObjC::MSG_PTR.call(app_delegate_class, ObjC.sel('alloc')), ObjC.sel('init'))
      ObjC::MSG_VOID_1.call(@app, ObjC.sel('setDelegate:'), @app_delegate)

      @view_class = ObjC.define_class('EchoesTerminalView', 'NSView', {
        'drawRect:'             => ['v@:{CGRect=dddd}', @draw_rect_closure],
        'keyDown:'              => ['v@:@', @key_down_closure],
        'keyUp:'                => ['v@:@', @key_up_closure],
        'flagsChanged:'         => ['v@:@', @flags_changed_closure],
        'acceptsFirstResponder' => ['c@:', @accepts_fr_closure],
        'timerFired:'           => ['v@:@', @timer_fired_closure],
        'isFlipped'             => ['c@:', @is_flipped_closure],
        'resetCursorRects'      => ['v@:', @reset_cursor_rects_closure],
        'scrollWheel:'          => ['v@:@', @scroll_wheel_closure],
        'mouseDown:'            => ['v@:@', @mouse_down_closure],
        'mouseDragged:'         => ['v@:@', @mouse_dragged_closure],
        'mouseMoved:'           => ['v@:@', @mouse_moved_closure],
        'mouseUp:'              => ['v@:@', @mouse_up_closure],
        'rightMouseDown:'       => ['v@:@', @right_mouse_down_closure],
        'rightMouseDragged:'    => ['v@:@', @right_mouse_dragged_closure],
        'rightMouseUp:'         => ['v@:@', @right_mouse_up_closure],
        'otherMouseDown:'       => ['v@:@', @other_mouse_down_closure],
        'otherMouseDragged:'    => ['v@:@', @other_mouse_dragged_closure],
        'otherMouseUp:'         => ['v@:@', @other_mouse_up_closure],
        'performKeyEquivalent:' => ['c@:@', @perform_key_equiv_closure],
        'setFrameSize:'         => ['v@:{CGSize=dd}', @set_frame_size_closure],
        'windowDidBecomeKey:'   => ['v@:@', @focus_gained_closure],
        'windowDidResignKey:'   => ['v@:@', @focus_lost_closure],
        'windowWillClose:'      => ['v@:@', @window_will_close_closure],
        'windowShouldClose:'    => ['c@:@', @window_should_close_closure],
        'showAbout:'             => ['v@:@', @show_about_closure],
        **profile_selectors,
        'newWindow:'             => ['v@:@', @new_window_closure],
        'newTab:'               => ['v@:@', @new_tab_closure],
        'editFile:'             => ['v@:@', @edit_file_closure],
        'closeTab:'             => ['v@:@', @close_tab_closure],
        'copy:'                 => ['v@:@', @copy_closure],
        'paste:'                => ['v@:@', @paste_closure],
        'selectAll:'            => ['v@:@', @select_all_closure],
        'increaseFontSize:'     => ['v@:@', @increase_font_closure],
        'decreaseFontSize:'     => ['v@:@', @decrease_font_closure],
        'resetFontSize:'        => ['v@:@', @reset_font_closure],
        'toggleFind:'           => ['v@:@', @toggle_find_closure],
        'findNext:'             => ['v@:@', @find_next_closure],
        'findPrevious:'         => ['v@:@', @find_prev_closure],
        'showPreviousTab:'      => ['v@:@', @prev_tab_closure],
        'showNextTab:'          => ['v@:@', @next_tab_closure],
        **(1..9).each_with_object({}) { |n, h|
          h["selectTab#{n}:"] = ['v@:@', @select_tab_closures[n - 1]]
        },
        'splitRight:'           => ['v@:@', @split_right_closure],
        'splitDown:'            => ['v@:@', @split_down_closure],
        'closePane:'            => ['v@:@', @close_pane_closure],
        'selectNextPane:'       => ['v@:@', @select_next_pane_closure],
        'selectPreviousPane:'   => ['v@:@', @select_prev_pane_closure],
        'toggleCopyMode:'       => ['v@:@', @toggle_copy_mode_closure],
        'togglePointer:'        => ['v@:@', @toggle_pointer_closure],
        'completionPicked:'     => ['v@:@', @completion_picked_closure],
        # NSTextInputClient protocol methods for IME
        'insertText:replacementRange:'                      => ['v@:@{_NSRange=QQ}', @insert_text_closure],
        'insertText:'                                       => ['v@:@', @insert_text_simple_closure],
        'doCommandBySelector:'                              => ['v@::', @do_command_closure],
        'setMarkedText:selectedRange:replacementRange:'     => ['v@:@{_NSRange=QQ}{_NSRange=QQ}', @set_marked_text_closure],
        'unmarkText'                                        => ['v@:', @unmark_text_closure],
        'hasMarkedText'                                     => ['c@:', @has_marked_text_closure],
        # markedRange / selectedRange return an NSRange (two 64-bit
        # words, x0 and x1 on arm64). A Fiddle::Closure can only set
        # x0, so like firstRectForCharacterRange: they go through the
        # forwardInvocation: path below.
        'validAttributesForMarkedText'                      => ['@@:', @valid_attrs_closure],
        'attributedSubstringForProposedRange:actualRange:'  => ['@@:{_NSRange=QQ}^{_NSRange=QQ}', @attr_substring_closure],
        # firstRectForCharacterRange:actualRange: is intentionally
        # not in the methods dict — it returns NSRect (4 doubles)
        # which Fiddle::Closure can't model. The runtime falls
        # through to the methodSignatureForSelector / forwardInvocation
        # pair below, which writes the rect via NSInvocation.
        'methodSignatureForSelector:'                       => ['@@::', @method_sig_closure],
        'forwardInvocation:'                                => ['v@:@', @forward_inv_closure],
        'respondsToSelector:'                               => ['c@::', @responds_to_sel_closure],
        'characterIndexForPoint:'                           => ['Q@:{CGPoint=dd}', @char_index_closure],
        'draggingEntered:'                                  => ['Q@:@', @dragging_entered_closure],
        'draggingUpdated:'                                  => ['Q@:@', @dragging_updated_closure],
        'draggingExited:'                                   => ['v@:@', @dragging_exited_closure],
        'performDragOperation:'                             => ['c@:@', @perform_drag_closure],
        'draggingSession:sourceOperationMaskForDraggingContext:' => ['Q@:@Q', @dragging_session_source_op_mask_closure],
        'draggingSession:endedAtPoint:operation:'           => ['v@:@{CGPoint=dd}Q', @dragging_session_ended_closure],
      })

      # Add NSTextInputClient protocol conformance for IME
      protocol = ObjC::GetProtocol.call('NSTextInputClient')
      ObjC::AddProtocol.call(@view_class, protocol) unless protocol.null?
    end

    def setup_timer
      @timer_view_id = @view.to_i
      @timer = ObjC::MSG_PTR_D_P_P_P_I.call(
        ObjC.cls('NSTimer'),
        ObjC.sel('scheduledTimerWithTimeInterval:target:selector:userInfo:repeats:'),
        1.0 / 60.0,
        @view,
        ObjC.sel('timerFired:'),
        Fiddle::Pointer.new(0),
        1
      )
    end

    def start_app
      ObjC::MSG_VOID.call(@app, ObjC.sel('run'))
    end

    # --- Callbacks ---

    def draw_rect(dirty_min_y = 0.0, dirty_max_y = Float::INFINITY)
      # Autorelease pool to prevent temporary object accumulation
      pool = ObjC::MSG_PTR.call(ObjC.cls('NSAutoreleasePool'), ObjC.sel('alloc'))
      pool = ObjC::MSG_PTR.call(pool, ObjC.sel('init'))

      tab = current_tab
      unless tab
        ObjC::MSG_VOID.call(pool, ObjC.sel('drain'))
        return
      end
      tbh = tab_bar_height
      gy_off = grid_y_offset

      # Fill dirty region background
      ObjC::MSG_VOID.call(@default_bg, ObjC.sel('setFill'))
      ObjC::NSRectFill.call(0.0, dirty_min_y, @cell_width * (@cols + 1), dirty_max_y - dirty_min_y)

      # Draw tab bar if it intersects the dirty region
      if tbh > 0
        tby = tab_bar_y
        if dirty_min_y < tby + tbh && dirty_max_y > tby
          draw_tab_bar(tbh, tby)
        end
      end

      # Draw all panes
      pane_rects = tab.pane_tree.layout(0, 0, @cols, @rows)
      pane_rects.each do |rect|
        pane = rect[:pane]
        px = rect[:x] * @cell_width
        py = gy_off + rect[:y] * @cell_height
        is_active = (pane == tab.active_pane)

        draw_pane_content(pane, px, py, dirty_min_y, dirty_max_y, is_active)
      end

      # Draw pane dividers and active pane border
      if !tab.pane_tree.single_pane?
        draw_pane_dividers(pane_rects, gy_off)
        draw_active_pane_border(tab, pane_rects, gy_off)
      end

      # Visual bell flash
      if @bell_flash > 0
        flash_color = make_color_with_alpha(make_color(1.0, 1.0, 1.0), 0.15)
        ObjC::MSG_VOID.call(flash_color, ObjC.sel('setFill'))
        ObjC::NSRectFill.call(0.0, gy_off, @cols * @cell_width, @rows * @cell_height)
      end


      # Draw search bar
      if @search_mode
        bar_h = @cell_height + 4.0
        bar_y = gy_off + @rows * @cell_height
        bar_bg = make_color(0.2, 0.2, 0.2)
        ObjC::MSG_VOID.call(bar_bg, ObjC.sel('setFill'))
        ObjC::NSRectFill.call(0.0, bar_y, @cols * @cell_width, bar_h)

        match_info = @search_matches.empty? ? "" : " [#{@search_index + 1}/#{@search_matches.size}]"
        mode_flags = []
        mode_flags << 'regex' if @search_regex_mode
        mode_flags << 'i'     if @search_case_insensitive
        mode_tag = mode_flags.empty? ? '' : " (#{mode_flags.join(', ')})"
        label = "Find#{mode_tag}: #{@search_query}_#{match_info}"
        ns_str = ObjC.nsstring(label)
        ns_attrs = ObjC.nsdict({
          ObjC::NSFontAttributeName => @font,
          ObjC::NSForegroundColorAttributeName => make_color(1.0, 1.0, 1.0),
        })
        ObjC::MSG_VOID_PT_1.call(ns_str, ObjC.sel('drawAtPoint:withAttributes:'), 4.0, bar_y + 2.0, ns_attrs)
      end

      ObjC::MSG_VOID.call(pool, ObjC.sel('drain'))
    end

    # How far above a dirty strip a multi-row anchor is looked for.
    MAX_MULTICELL_ROWS = 16

    def draw_pane_content(pane, px, py, dirty_min_y, dirty_max_y, is_active)
      screen = pane.screen
      scrollback = screen.scrollback
      # Scrollback can shrink under a scrolled-back view (alternate
      # screen, ED 3); an offset past its size indexed negative rows
      # and left the pane blank until the next key.
      pane.scroll_offset = pane.scroll_offset.clamp(0, scrollback.size)
      visible_start = scrollback.size - pane.scroll_offset
      pane_rows = screen.rows
      pane_cols = screen.cols

      copy_mode = pane.copy_mode

      # Per-pane gradient background (set via OSC 7772 ;bg-gradient).
      # Drawn before any cells so cell-level bg colors paint on top.
      draw_pane_background(screen.background, px, py, pane_cols, pane_rows) if screen.background
      draw_pane_fills(screen.bg_fills, px, py, pane_cols, pane_rows) if screen.bg_fills && !screen.bg_fills.empty?

      # Kitty graphics z<0 placements blit BEFORE cells, so cell glyphs
      # (and explicit cell bg fills) draw on top. Sorted ascending by
      # z so a less-negative z stacks atop a more-negative one. Cells
      # with the default (transparent) bg skip the fill rect — the
      # placement shows through; cells with an explicit ANSI bg paint
      # opaque and occlude the placement at those cells.
      below = screen.placements.select { |pl| pl[:z_index].to_i < 0 }
      if !below.empty?
        below.sort_by { |pl| pl[:z_index].to_i }.each do |pl|
          blit_kitty_placement(pl, px, py, pane_rows)
        end
      end

      # A multi-row cell (OSC 66 s=2, a sixel) is drawn by its anchor
      # row. When the dirty strip covers only its lower rows, the
      # background fill erases that part, so the anchor row must be
      # drawn too; AppKit's clip keeps the rest of it untouched.
      first_dirty_row = ((dirty_min_y - py) / @cell_height).floor
      draw_from = first_dirty_row
      ([first_dirty_row - MAX_MULTICELL_ROWS, 0].max...first_dirty_row).each do |r|
        src = visible_start + r
        row = src < scrollback.size ? scrollback[src] : screen.grid[src - scrollback.size]
        next unless row
        reaches = row.any? { |cell| cell.multicell.is_a?(Hash) && r + cell.multicell[:rows].to_i > first_dirty_row }
        draw_from = r if reaches && r < draw_from
      end

      pane_rows.times do |r|
        y = py + r * @cell_height
        next if r < draw_from || y > dirty_max_y
        src = visible_start + r
        row = if src < scrollback.size
                scrollback[src]
              elsif src - scrollback.size < screen.grid.size
                screen.grid[src - scrollback.size]
              end
        next unless row

        # Cell-background fills snap their left/right (and
        # top/bottom) to integer pixel boundaries against the
        # *next* cell's left edge. When @cell_width is fractional
        # (most monospace fonts at most sizes), independent per-
        # cell rounding leaves sub-pixel AA seams between adjacent
        # fills, which visibly stripe solid-bg regions (selection
        # ranges, search matches, SF_DATALESS-file highlights from
        # `ls`, …). Snapping with the next-boundary trick
        # guarantees neighbors share an exact device-pixel edge,
        # which is what makes the seams disappear.
        snap_fill = lambda do |fx, fy, fw, fh|
          x0 = fx.round
          x1 = (fx + fw).round
          y0 = fy.round
          y1 = (fy + fh).round
          # Within a row the bg pre-pass below already coalesces adjacent
          # same-colour cells into one rect, so internal x-seams are
          # gone. Across rows, though, every drawn row is still its own
          # rect — and in OSC 7772 capture the PDF viewer anti-aliases
          # each rect's bottom edge, producing faint horizontal lines
          # between rows of a multi-line code block. Overdraw the
          # bottom by 0.5 px so the next row's fill paints over the
          # anti-aliased edge. Top isn't extended — the row above
          # already covered our top edge with its own 0.5-px extension.
          ObjC::NSRectFill.call(x0.to_f, y0.to_f, (x1 - x0).to_f, (y1 - y0).to_f + 0.5)
        end

        # Pre-pass: coalesce adjacent same-colour cell backgrounds into
        # one rect per run, EMITTED BEFORE the text loop so the row's
        # bg fills land in the PDF stream first (text draws on top).
        #
        # Why: per-cell snap_fills tile pixel-perfect on screen, but
        # OSC 7772 capture goes through `dataWithPDFInsideRect:`, which
        # records every NSRectFill as a separate vector path. PDF
        # viewers anti-alias each path's edges independently, and N
        # adjacent same-colour rects (each glyph of a code block, each
        # cell of a search highlight, …) end up with faint seam lines
        # between every pair — visible as a grid through the dim-gray
        # bg in exported decks. One rect per run has no internal
        # boundaries, so no seams.
        #
        # Handles both regular cells and multicell anchors. A run
        # extends only when the next cell shares (top_y, bot_y, colour)
        # AND is x-adjacent — multicell anchors that span 2 rows still
        # coalesce with each other (code-block glyphs at scale=2 all
        # have block_h = 2 × @cell_height) but won't fold into a 1-row
        # regular-cell run beside them.
        # Column indices are tracked as integers (start_c, next_c) and
        # converted to pixels only at flush. `@cell_width` is fractional
        # (font measurement), so `px + (c_prev + mc_cols) * cw` and
        # `px + c_prev * cw + mc_cols * cw` can differ by a float ULP —
        # which is enough to break the coalesce mid-row and leave a
        # vertical seam between two same-colour rects.
        bg_run_start_c = nil
        bg_run_next_c  = nil   # exclusive — the column an x-adjacent cell would start at
        bg_run_top_y   = nil
        bg_run_bot_y   = nil
        bg_run_color   = nil
        flush_bg_run = lambda do
          break if bg_run_start_c.nil?
          start_x = px + bg_run_start_c * @cell_width
          end_x   = px + bg_run_next_c  * @cell_width
          ObjC::MSG_VOID.call(bg_run_color, ObjC.sel('setFill'))
          snap_fill.call(start_x, bg_run_top_y,
                         end_x - start_x,
                         bg_run_bot_y - bg_run_top_y)
          bg_run_start_c = nil
          bg_run_next_c  = nil
          bg_run_top_y   = nil
          bg_run_bot_y   = nil
          bg_run_color   = nil
        end

        row.each_with_index do |cell, c|
          next if cell.width == 0 || cell.multicell == :cont

          # Column count + vertical extent for this cell. Multicell
          # anchors carry their own cols × rows; regular cells span
          # 1 column (or 2 for full-width chars) and one cell of height.
          if cell.multicell.is_a?(Hash)
            mc = cell.multicell
            width_c = mc[:cols]
            top_y   = y
            bot_y   = y + mc[:rows] * @cell_height
          else
            width_c = (cell.width == 2 ? 2 : 1)
            top_y   = y
            bot_y   = y + @cell_height
          end

          # Mirror the kind+colour priority from the main loop's
          # snap_fill block so the pre-pass paints exactly the same
          # rectangles it used to — only coalesced.
          cell_bg_val = cell.bg
          cell_fg_val = cell.fg
          if cell.inverse
            cell_fg_val, cell_bg_val = cell_bg_val, cell_fg_val
          end
          has_bg_pre = !cell_bg_val.nil? || cell.inverse

          selected_pre = is_active && cell_selected?(src, c)
          is_match_pre = is_active && @search_mode && search_match_at?(src, c)
          is_current_match_pre = is_active && @search_mode && current_search_match_at?(src, c)
          if copy_mode&.active && copy_mode.selecting?
            sel_start, sel_end = [copy_mode.selection_start, copy_mode.selection_end].sort_by { |p| [p[0], p[1]] }
            cm_abs_row = scrollback.size + r - pane.scroll_offset
            if cm_abs_row >= scrollback.size + sel_start[0] && cm_abs_row <= scrollback.size + sel_end[0]
              cm_row = cm_abs_row - scrollback.size
              if cm_row == sel_start[0] && cm_row == sel_end[0]
                selected_pre = c >= sel_start[1] && c <= sel_end[1]
              elsif cm_row == sel_start[0]
                selected_pre = c >= sel_start[1]
              elsif cm_row == sel_end[0]
                selected_pre = c <= sel_end[1]
              else
                selected_pre = true
              end
            end
          end

          fill_color =
            if is_current_match_pre then @search_current_color
            elsif is_match_pre      then @search_match_color
            elsif selected_pre      then @selection_color
            elsif has_bg_pre
              default_bg_pre = cell.inverse ? @default_fg : @default_bg
              resolve_color(cell_bg_val, default_bg_pre)
            end

          extends_run = !bg_run_start_c.nil? && fill_color &&
                        fill_color.to_i == bg_run_color.to_i &&
                        top_y == bg_run_top_y &&
                        bot_y == bg_run_bot_y &&
                        c == bg_run_next_c     # integer-column adjacency
          flush_bg_run.call unless extends_run

          if fill_color
            bg_run_start_c ||= c
            bg_run_color   ||= fill_color
            bg_run_top_y   ||= top_y
            bg_run_bot_y   ||= bot_y
            bg_run_next_c    = c + width_c
          end
        end
        flush_bg_run.call

        # Text-run accumulator. We batch consecutive cells with
        # matching style into one drawAtPoint call so the font
        # shaper sees adjacent characters and can apply ligatures
        # (`=>`, `!=`, `<=`, etc.) on fonts that have them.
        # Anything that can't extend the run (multicell, blank
        # non-bg cell, style change) flushes it first.
        run_chars   = +''
        run_start_c = nil
        run_attrs   = nil
        run_font    = nil
        run_sig     = nil
        flush_run = lambda do
          next if run_chars.empty?
          ns_run = ObjC.nsstring(run_chars)
          run_x  = px + run_start_c * @cell_width
          run_dy = y + y_offset_for_font(run_font)
          ObjC::MSG_VOID_PT_1.call(ns_run, ObjC.sel('drawAtPoint:withAttributes:'),
                                   run_x, run_dy, run_attrs)
          run_chars   = +''
          run_start_c = nil
          run_attrs   = nil
          run_font    = nil
          run_sig     = nil
        end

        row.each_with_index do |cell, c|
          if cell.width == 0 || cell.multicell == :cont
            flush_run.call
            next
          end

          fg_val = cell.fg
          bg_val = cell.bg
          default_fg = @default_fg
          default_bg = @default_bg
          if cell.inverse
            fg_val, bg_val = bg_val, fg_val
            default_fg, default_bg = default_bg, default_fg
          end

          fg_color = resolve_color(fg_val, default_fg)
          bg_color = resolve_color(bg_val, default_bg)

          if cell.bold && fg_val.is_a?(Integer) && fg_val < 8
            fg_color = @colors[fg_val + 8]
          end

          has_bg = !bg_val.nil? || cell.inverse

          selected = is_active && cell_selected?(src, c)
          is_match = is_active && @search_mode && search_match_at?(src, c)
          is_current_match = is_active && @search_mode && current_search_match_at?(src, c)

          # Copy mode selection highlight
          if copy_mode&.active && copy_mode.selecting?
            sel_start, sel_end = [copy_mode.selection_start, copy_mode.selection_end].sort_by { |p| [p[0], p[1]] }
            cm_abs_row = scrollback.size + r - pane.scroll_offset
            if cm_abs_row >= scrollback.size + sel_start[0] && cm_abs_row <= scrollback.size + sel_end[0]
              cm_row = cm_abs_row - scrollback.size
              if cm_row == sel_start[0] && cm_row == sel_end[0]
                selected = c >= sel_start[1] && c <= sel_end[1]
              elsif cm_row == sel_start[0]
                selected = c >= sel_start[1]
              elsif cm_row == sel_end[0]
                selected = c <= sel_end[1]
              else
                selected = true
              end
            end
          end

          if cell.multicell.is_a?(Hash)
            flush_run.call
            mc = cell.multicell
            x = px + c * @cell_width
            block_w = mc[:cols] * @cell_width
            block_h = mc[:rows] * @cell_height

            # Bg fill for this multicell anchor was emitted in the
            # row's pre-pass above (coalesced with adjacent anchors
            # that share block_h / colour) so we don't tile per-glyph
            # rects in OSC 7772 captures — that's where code-block
            # vertical seams used to come from.

            if mc[:sixel]
              draw_sixel_image(mc[:sixel], x, y, block_w, block_h)
              next
            end

            next if cell.char == " " && !has_bg

            # Per OSC 66 spec, n=/d= define a fraction *of* the scale.
            # Effective glyph size is `s × n/d`. The reserved block
            # stays at the full s×s*width — n=/d= shrink (or grow) the
            # glyph within that block, paired with v=/h= for placement.
            # Example: `s=2:n=1:d=2:v=2;●` reserves 2×2 cells and draws
            # a 1-cell ● centered vertically inside it.
            effective_scale = mc[:scale].to_f
            if mc[:frac_d] > 0 && mc[:frac_n] > 0
              effective_scale *= mc[:frac_n].to_f / mc[:frac_d]
            end
            scaled_font = ObjC.retain(create_nsfont(@font_size * effective_scale, family: mc[:family]))
            # Capture the regular line height *before* possibly swapping
            # in the bold variant so we can re-align the bold baseline
            # below — bold fonts often report a larger
            # defaultLineHeightForFont and otherwise sit visually lower
            # than adjacent non-bold OSC 66 cells (same fix the cell-loop
            # path does via y_offset_for_font for same-family bold).
            regular_scaled_lh = ObjC::MSG_RET_D.call(scaled_font, ObjC.sel('defaultLineHeightForFont'))
            if cell.bold
              regular = scaled_font
              scaled_font = ObjC.retain(create_bold_nsfont(regular))
              ObjC.release(regular)
            end

            # OSC 7772 cell-alpha on a multicell — applied to the fg in
            # exactly the same way the put_char path does, so OSC 66
            # paragraphs (the dominant body-text path) honour the fade
            # too. The anchor cell captures alpha at write time via
            # copy_from in place_multicell_block.
            mc_fg_color = cell.alpha < 1.0 ? make_color_with_alpha(fg_color, cell.alpha) : fg_color

            draw_attrs = {
              ObjC::NSFontAttributeName => scaled_font,
              ObjC::NSForegroundColorAttributeName => mc_fg_color,
            }
            if cell.underline
              draw_attrs[ObjC::NSUnderlineStyleAttributeName] = ObjC.nsnumber_int(1)
            end
            if cell.strikethrough
              draw_attrs[ObjC::NSStrikethroughStyleAttributeName] = ObjC.nsnumber_int(1)
            end
            ns_attrs = ObjC.nsdict(draw_attrs)
            ns_char = cached_nsstring(cell.char)

            text_w = ObjC::MSG_RET_D_1.call(ns_char, ObjC.sel('sizeWithAttributes:'), ns_attrs)

            draw_x = case mc[:halign]
                      when 1 then x + block_w - text_w
                      when 2 then x + (block_w - text_w) / 2.0
                      else x
                      end

            scaled_ascender = ObjC::MSG_RET_D.call(scaled_font, ObjC.sel('ascender'))
            scaled_descender = ObjC::MSG_RET_D.call(scaled_font, ObjC.sel('descender'))
            scaled_leading = ObjC::MSG_RET_D.call(scaled_font, ObjC.sel('leading'))
            text_h = scaled_ascender - scaled_descender + scaled_leading

            draw_y = case mc[:valign]
                      when 1 then y + block_h - text_h
                      when 2 then y + (block_h - text_h) / 2.0
                      when 3
                        # Baseline-align mode (Echoes extension). All
                        # multicells on the same anchor row that share
                        # the same `s=` end up with their baselines on
                        # the same y, regardless of font / scale / n/d.
                        # Target baseline sits at "last cell's natural
                        # baseline within the block" — i.e. the bottom
                        # row of the block, treated as if it were a
                        # single body cell with @font's natural metrics.
                        # Concretely: baseline_y = block_top +
                        # block_h - cell_h + @font_default_ascender.
                        # We solve for draw_y from "drawAtPoint sets
                        # line-box top, baseline = top + ascender":
                        #   draw_y = baseline_y - scaled_ascender.
                        # Big and small spans pick different draw_y
                        # values to land on the SAME baseline_y.
                        # For tall scaled text whose ascender exceeds
                        # block_h - cell_h, draw_y goes negative within
                        # the block and the glyph top extends above —
                        # which matches how a real baseline-shared row
                        # with mixed sizes is supposed to look.
                        y + block_h - @cell_height + @font_default_ascender - scaled_ascender
                      else y
                      end

            # Baseline compensation: same-family bold variants
            # report a larger defaultLineHeightForFont; shifting
            # by LH-delta puts the bold baseline back on the same
            # row as the regular run beside it. (OSC 66 doesn't
            # mix unrelated families in a single run, so the
            # ascender-delta fork the cell-loop path needs doesn't
            # apply here.)
            drawn_lh = ObjC::MSG_RET_D.call(scaled_font, ObjC.sel('defaultLineHeightForFont'))
            draw_y += (regular_scaled_lh - drawn_lh)

            if mc[:flip_h] || mc[:flip_v]
              # Mirror the glyph(s) around the multicell block's
              # center. Negative-scale the CTM along the requested
              # axis and translate twice so the flip pivots on the
              # block midpoint rather than the origin — keeps the
              # glyph(s) inside the reserved cell rect.
              ns_ctx = ObjC::MSG_PTR.call(ObjC.cls('NSGraphicsContext'), ObjC.sel('currentContext'))
              cg_ctx = ObjC::MSG_PTR.call(ns_ctx, ObjC.sel('CGContext'))
              cx = x + block_w / 2.0
              cy = y + block_h / 2.0
              sx = mc[:flip_h] ? -1.0 : 1.0
              sy = mc[:flip_v] ? -1.0 : 1.0
              ObjC::CGContextSaveGState.call(cg_ctx)
              ObjC::CGContextTranslateCTM.call(cg_ctx, cx, cy)
              ObjC::CGContextScaleCTM.call(cg_ctx, sx, sy)
              ObjC::CGContextTranslateCTM.call(cg_ctx, -cx, -cy)
              ObjC::MSG_VOID_PT_1.call(ns_char, ObjC.sel('drawAtPoint:withAttributes:'), draw_x, draw_y, ns_attrs)
              ObjC::CGContextRestoreGState.call(cg_ctx)
            else
              ObjC::MSG_VOID_PT_1.call(ns_char, ObjC.sel('drawAtPoint:withAttributes:'), draw_x, draw_y, ns_attrs)
            end
            ObjC.release(scaled_font)
          else
            x = px + c * @cell_width
            cell_w = cell.width == 2 ? @cell_width * 2 : @cell_width

            # Cell-bg fills are emitted in the row's pre-pass above
            # (one coalesced rect per same-colour run) so PDF capture
            # doesn't accumulate per-cell seams. Selection / search /
            # has_bg / inverse are still computed locally because the
            # text-emission path below reads them for blank-cell run
            # breaks, concealed-text masking, and fg/bg colour choice.

            if cell.char == " " && !has_bg && !selected && !is_match
              flush_run.call
              next
            end

            base_font = cell.bold ? @bold_font : font_for_char(cell.char)
            if cell.italic
              base_font = create_italic_nsfont(base_font)
            end
            if cell.concealed || (cell.blink && !@cursor_blink_on)
              fg_color = bg_color
            elsif cell.faint
              fg_color = faint_color_for(fg_color)
            end
            # OSC 7772 cell-alpha — translucent text against whatever's
            # below (slide bg fill, screen bg). Sits AFTER faint so a
            # CSI faint run inside a half-opacity fade compounds: 0.5
            # faint × 0.4 alpha = 0.2 effective. Background fill stays
            # opaque in v1, so text-on-bg fades only the glyph.
            if cell.alpha < 1.0
              fg_color = make_color_with_alpha(fg_color, cell.alpha)
            end

            underline_color = cell.underline && cell.underline_color ? resolve_color(cell.underline_color, nil) : nil
            # A glyph from a fallback font advances by that font's own
            # width, so a run of them drifts off the cell grid (btop's
            # braille graphs, Nerd Font icons). Such cells are drawn one
            # per cell: the run key carries the column.
            per_cell = base_font.to_i != @font.to_i && base_font.to_i != @bold_font.to_i
            sig = [base_font.to_i, fg_color.to_i, cell.underline, underline_color.to_i,
                   cell.strikethrough, cell.alpha, per_cell ? c : nil]
            if run_sig != sig
              flush_run.call
              run_sig     = sig
              run_start_c = c
              run_font    = base_font
              attrs = {
                ObjC::NSFontAttributeName            => base_font,
                ObjC::NSForegroundColorAttributeName => fg_color,
                # Ligature value `2` requests all discretionary
                # ligatures (`=>`, `!=`, `<=`, `>=`, etc.) on
                # fonts like Fira Code that ship them; default
                # `0` only does fi/fl-style essential ones.
                ObjC::NSLigatureAttributeName        => ObjC.nsnumber_int(2),
              }
              if cell.underline
                attrs[ObjC::NSUnderlineStyleAttributeName] = ObjC.nsnumber_int(self.class.underline_style_mask(cell.underline))
                attrs[ObjC::NSUnderlineColorAttributeName] = underline_color if underline_color
              end
              attrs[ObjC::NSStrikethroughStyleAttributeName] = ObjC.nsnumber_int(1) if cell.strikethrough
              run_attrs = ObjC.nsdict(attrs)
            end
            run_chars << cell.char
          end
        end
        flush_run.call
      end

      # Re-blit kitty graphics z>=0 placements ON TOP of the rendered
      # cells. (z<0 placements were drawn above before the cell loop,
      # so cell text appears in front of them.) Anchors are stored as
      # logical cell coords on the Screen; we convert to pixels here
      # using current cell metrics so font-size and pane-resize changes
      # pick up the right pixel position automatically — placements
      # need no bookkeeping when @cell_width / @cell_height shift.
      screen.placements
        .select { |pl| pl[:z_index].to_i >= 0 }
        .sort_by { |pl| pl[:z_index].to_i }
        .each { |pl| blit_kitty_placement(pl, px, py, pane_rows) }

      # Draw cursor or copy mode cursor
      if copy_mode&.active
        # Copy mode cursor (inverse block). cursor_row is relative to
        # the grid (negative = scrollback); the view is shifted by the
        # pane's scroll_offset, which copy_mode_key_down keeps in step
        # with the cursor.
        cm_row = copy_mode.cursor_row + pane.scroll_offset
        if cm_row >= 0 && cm_row < pane_rows
          cx = px + copy_mode.cursor_col * @cell_width
          cy = py + cm_row * @cell_height
          ObjC::MSG_VOID.call(@copy_mode_cursor_color, ObjC.sel('setFill'))
          ObjC::NSRectFill.call(cx, cy, @cell_width, @cell_height)
        end
      elsif pane.scroll_offset == 0 && screen.cursor.visible
        style = screen.cursor_style
        blink = style.odd? || style == 0
        cx = px + screen.cursor.col * @cell_width
        cy = py + screen.cursor.row * @cell_height

        if @window_focused
          # Active window: filled cursor (blinking if requested)
          if !blink || (is_active ? @cursor_blink_on : true)
            cursor_color = is_active ? @cursor_ns_color : @inactive_pane_cursor_color
            ObjC::MSG_VOID.call(cursor_color, ObjC.sel('setFill'))
            case style
            when 3, 4 # underline
              ObjC::NSRectFill.call(cx, cy + @cell_height - 2.0, @cell_width, 2.0)
            when 5, 6 # bar
              ObjC::NSRectFill.call(cx, cy, 2.0, @cell_height)
            else # block (0, 1, 2)
              ObjC::NSRectFill.call(cx, cy, @cell_width, @cell_height)
              # Draw character under cursor with inverted colors
              if screen.cursor.row < pane_rows && screen.cursor.col < pane_cols
                cell = screen.grid[screen.cursor.row][screen.cursor.col]
                if cell.char != ' '
                  inv_fg = @default_bg
                  cursor_font = cell.bold ? @bold_font : font_for_char(cell.char)
                  ns_attrs = ObjC.nsdict({
                    ObjC::NSFontAttributeName => cursor_font,
                    ObjC::NSForegroundColorAttributeName => inv_fg,
                  })
                  ns_char = cached_nsstring(cell.char)
                  dy = cy + y_offset_for_font(cursor_font)
                  ObjC::MSG_VOID_PT_1.call(ns_char, ObjC.sel('drawAtPoint:withAttributes:'), cx, dy, ns_attrs)
                end
              end
            end
          end
        else
          # Inactive window: hollow square outline (no blinking)
          ObjC::MSG_VOID.call(@cursor_ns_color, ObjC.sel('setFill'))
          ObjC::NSRectFill.call(cx, cy, @cell_width, 1.0)                       # top
          ObjC::NSRectFill.call(cx, cy + @cell_height - 1.0, @cell_width, 1.0)  # bottom
          ObjC::NSRectFill.call(cx, cy, 1.0, @cell_height)                      # left
          ObjC::NSRectFill.call(cx + @cell_width - 1.0, cy, 1.0, @cell_height)  # right
        end
      end

      # Draw marked text (IME composition) at cursor position (active pane only)
      if is_active && @marked_text && pane.scroll_offset == 0
        mx = px + screen.cursor.col * @cell_width
        my = py + screen.cursor.row * @cell_height
        marked_width = @marked_text.each_char.sum { |c| c.ord > 0x7F ? @cell_width * 2 : @cell_width }

        ime_bg = make_color(0.2, 0.2, 0.35)
        ObjC::MSG_VOID.call(ime_bg, ObjC.sel('setFill'))
        ObjC::NSRectFill.call(mx, my, marked_width, @cell_height)

        ns_str = ObjC.nsstring(@marked_text)
        ns_attrs = ObjC.nsdict({
          ObjC::NSFontAttributeName => @font,
          ObjC::NSForegroundColorAttributeName => make_color(1.0, 1.0, 1.0),
          ObjC::NSUnderlineStyleAttributeName => ObjC.nsnumber_int(1),
        })
        ObjC::MSG_VOID_PT_1.call(ns_str, ObjC.sel('drawAtPoint:withAttributes:'), mx, my, ns_attrs)
      end
    end

    def draw_pane_dividers(pane_rects, gy_off)
      return if pane_rects.size <= 1

      ObjC::MSG_VOID.call(@pane_divider_color, ObjC.sel('setFill'))

      pane_rects.each do |rect|
        px = rect[:x] * @cell_width
        py = gy_off + rect[:y] * @cell_height
        pw = rect[:w] * @cell_width
        ph = rect[:h] * @cell_height

        # Draw right edge divider (if not at the far right)
        if rect[:x] + rect[:w] < @cols
          ObjC::NSRectFill.call(px + pw - 0.5, py, 1.0, ph)
        end

        # Draw bottom edge divider (if not at the very bottom)
        if rect[:y] + rect[:h] < @rows
          ObjC::NSRectFill.call(px, py + ph - 0.5, pw, 1.0)
        end
      end
    end

    def draw_active_pane_border(tab, pane_rects, gy_off)
      active_rect = pane_rects.find { |r| r[:pane] == tab.active_pane }
      return unless active_rect

      ObjC::MSG_VOID.call(@active_pane_border_color, ObjC.sel('setFill'))

      px = active_rect[:x] * @cell_width
      py = gy_off + active_rect[:y] * @cell_height
      pw = active_rect[:w] * @cell_width
      ph = active_rect[:h] * @cell_height

      # Top border
      ObjC::NSRectFill.call(px, py, pw, 2.0)
      # Bottom border
      ObjC::NSRectFill.call(px, py + ph - 2.0, pw, 2.0)
      # Left border
      ObjC::NSRectFill.call(px, py, 2.0, ph)
      # Right border
      ObjC::NSRectFill.call(px + pw - 2.0, py, 2.0, ph)
    end

    def perform_key_equivalent(event_ptr)
      0
    end

    def key_down(event_ptr)
      if @search_mode
        search_key_down(event_ptr)
        return
      end

      tab = current_tab
      return unless tab
      pane = tab.active_pane
      return unless pane

      # Copy mode intercepts all keys
      if pane.copy_mode&.active
        copy_mode_key_down(event_ptr, pane)
        return
      end

      @selection_anchor = nil
      @selection_end = nil
      @selection_word_anchor = nil

      flags = ObjC::MSG_RET_L.call(event_ptr, ObjC.sel('modifierFlags'))
      chars_ns = ObjC::MSG_PTR.call(event_ptr, ObjC.sel('charactersIgnoringModifiers'))
      chars = ObjC.to_ruby_string(chars_ns)
      return if chars.empty?

      # Snap-to-bottom on most key events. Exception: Cmd+Shift+Up/Down
      # is the OSC 133 jump-to-prompt nav, which sets @scroll_offset
      # itself — clobbering it here would defeat repeated presses.
      is_prompt_nav = (flags & (ObjC::NSEventModifierFlagCommand | ObjC::NSEventModifierFlagShift)) ==
                      (ObjC::NSEventModifierFlagCommand | ObjC::NSEventModifierFlagShift) &&
                      (chars == "\u{F700}" || chars == "\u{F701}")
      unless is_prompt_nav
        pane.scroll_offset = 0
        pane.scroll_accum = 0.0
      end

      # Viewer panes (rvim-backed) consume keys directly via
      # `pane.handle_key`, not via a pty. Without this branch the
      # legacy PTY path below tries to write keystrokes to a
      # non-existent pty fd, so vim never sees the input.
      if pane.editor?
        pane.handle_key(chars: chars, flags: flags)
        ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
        return
      end

      # Embedded-shell panes don't speak the byte-stream / escape-code
      # protocol; they have an in-Echoes line editor that submits
      # finished lines to a Rubish::REPL via direct method calls.
      if pane.embedded?
        # Tab with multiple completion candidates: show a native NSMenu
        # popup at the cursor cell instead of letting Pane print the
        # candidates inline. Single-candidate completion stays inline.
        if chars == "\t" && !pane.embedded_shell.running?
          req = pane.completion_request
          if req && req[:candidates].size > 1
            show_completion_popup(pane, req)
            ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
            return
          end
        end
        pane.handle_key(chars: chars, flags: flags)
        ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
        return
      end

      # kitty keyboard protocol: once the program has pushed flags, the
      # encoder decides; :legacy hands the key back to the paths below.
      kflags = pane.screen.keyboard_flags
      if kflags != 0 && @marked_text.nil?
        key = kitty_key(event_ptr, flags, key_repeat?(event_ptr) ? :repeat : :press)
        seq = key && KittyKeyboard.encode(key, kflags)
        if seq.is_a?(String)
          pane.write_input(seq)
          return
        elsif seq.nil? && key
          return
        end
      elsif kflags == 0 && pane.screen.modify_other_keys > 0 && @marked_text.nil?
        # xterm's modifyOtherKeys, for programs that predate the kitty
        # protocol (Vim, Emacs). Kitty flags take precedence.
        key = kitty_key(event_ptr, flags, :press)
        seq = key && ModifyOtherKeys.encode(key, pane.screen.modify_other_keys)
        if seq.is_a?(String)
          pane.write_input(seq)
          return
        end
      end

      mod = modifier_param(flags)

      if chars == "\u{19}"  # NSBackTabCharacter (Shift+Tab on macOS)
        pane.write_input("\e[Z")
      elsif mod > 1 && (seq = map_modified_key(chars, mod))
        pane.write_input(seq)
      elsif (flags & ObjC::NSEventModifierFlagControl) != 0 && (ctrl_seq = self.class.control_sequence(chars, flags))
        pane.write_input(ctrl_seq)
      elsif (flags & ObjC::NSEventModifierFlagOption) != 0 && self.class.option_is_alt?(flags, Echoes.config.option_as_alt)
        pane.write_input("\e#{chars}")
      else
        # (An Option key not configured as Alt falls through here and
        # composes through the input method: Option+e then e → é.)
        # Route through input method for IME support. The event is
        # autoreleased; keep the reference only for the duration of
        # the call, or a doCommandBySelector: arriving later (some
        # input methods send one outside keyDown) would read freed
        # memory.
        @current_event = event_ptr
        begin
          arr = ObjC::MSG_PTR_1.call(ObjC.cls('NSArray'), ObjC.sel('arrayWithObject:'), event_ptr)
          ObjC::MSG_VOID_1.call(@view, ObjC.sel('interpretKeyEvents:'), arr)
        ensure
          @current_event = nil
        end
      end
    rescue Errno::EIO, IOError
      close_tab(@active_tab)
    end

    def copy_mode_key_down(event_ptr, pane)
      chars_ns = ObjC::MSG_PTR.call(event_ptr, ObjC.sel('characters'))
      chars = ObjC.to_ruby_string(chars_ns)
      flags = ObjC::MSG_RET_L.call(event_ptr, ObjC.sel('modifierFlags'))

      key = if (flags & ObjC::NSEventModifierFlagControl) != 0
              (chars[0].ord & 0x1F).chr
            else
              chars
            end

      result = pane.copy_mode.handle_key(key)
      # Keep the copy-mode cursor on screen: scroll history into view
      # when it moves above the grid, and back down when it returns.
      if pane.copy_mode
        pane.scroll_offset = pane.copy_mode.scroll_offset_to_show_cursor(pane.scroll_offset)
      end
      case result
      when :exit
        pane.copy_mode = nil
      when :yank
        text = pane.copy_mode.selected_text
        unless text.empty?
          pb = ObjC::MSG_PTR.call(ObjC.cls('NSPasteboard'), ObjC.sel('generalPasteboard'))
          ObjC::MSG_PTR.call(pb, ObjC.sel('clearContents'))
          ObjC::MSG_PTR_2.call(pb, ObjC.sel('setString:forType:'), ObjC.nsstring(text), ObjC::NSPasteboardTypeString)
        end
        pane.copy_mode.exit
        pane.copy_mode = nil
      end
      ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
    end

    # --- kitty keyboard protocol events ---

    # Releases are only reported when the program asked for event types.
    def key_up(event_ptr)
      pane = kitty_target_pane
      return unless pane
      kflags = pane.screen.keyboard_flags
      return if kflags & KittyKeyboard::REPORT_EVENTS == 0

      flags = ObjC::MSG_RET_L.call(event_ptr, ObjC.sel('modifierFlags'))
      key = kitty_key(event_ptr, flags, :release)
      seq = key && KittyKeyboard.encode(key, kflags)
      pane.write_input(seq) if seq.is_a?(String)
    rescue Errno::EIO, IOError
      nil
    end

    # Modifier keys on their own exist only once all keys are reported.
    def flags_changed(event_ptr)
      pane = kitty_target_pane
      return unless pane
      kflags = pane.screen.keyboard_flags
      return if kflags & KittyKeyboard::REPORT_ALL == 0

      flags = ObjC::MSG_RET_L.call(event_ptr, ObjC.sel('modifierFlags'))
      key_code = ObjC::MSG_RET_L.call(event_ptr, ObjC.sel('keyCode')) & 0xFFFF
      name, event = self.class.modifier_key_change(key_code, flags)
      return unless name

      key = KittyKeyboard::Key.new(functional: name, event: event,
                                   mods: self.class.kitty_modifiers(flags, Echoes.config.option_as_alt))
      seq = KittyKeyboard.encode(key, kflags)
      pane.write_input(seq) if seq.is_a?(String)
    rescue Errno::EIO, IOError
      nil
    end

    # The pane whose program may have pushed keyboard flags; nil while
    # something in Echoes itself (search, copy mode, the editor, the
    # embedded shell) owns the keyboard.
    def kitty_target_pane
      return nil if @search_mode
      pane = current_tab&.active_pane
      return nil unless pane
      return nil if pane.copy_mode&.active || pane.editor? || pane.embedded?
      pane
    end

    def key_repeat?(event_ptr)
      (ObjC::MSG_RET_L.call(event_ptr, ObjC.sel('isARepeat')) & 0xFF) != 0
    end

    # Build the encoder's view of an NSEvent. Returns nil for a dead key
    # that the input method is composing (Option+e before the e), so
    # the composition still happens even while a program wants every
    # key as an escape code.
    def kitty_key(event_ptr, flags, event)
      chars = ObjC.to_ruby_string(ObjC::MSG_PTR.call(event_ptr, ObjC.sel('characters')))
      unshifted = ObjC.to_ruby_string(ObjC::MSG_PTR_L.call(event_ptr, ObjC.sel('charactersByApplyingModifiers:'), 0))
      shifted = ObjC.to_ruby_string(ObjC::MSG_PTR_L.call(event_ptr, ObjC.sel('charactersByApplyingModifiers:'),
                                                       ObjC::NSEventModifierFlagShift))
      key_code = ObjC::MSG_RET_L.call(event_ptr, ObjC.sel('keyCode')) & 0xFFFF
      numpad = (flags & ObjC::NSEventModifierFlagNumericPad) != 0
      option_held = (flags & ObjC::NSEventModifierFlagOption) != 0
      option_is_alt = option_held && self.class.option_is_alt?(flags, Echoes.config.option_as_alt)

      functional = self.class.functional_key_for(unshifted.empty? ? chars : unshifted, numpad)
      if functional.nil? && chars.empty? && (flags & (ObjC::NSEventModifierFlagControl | ObjC::NSEventModifierFlagCommand)) == 0 && !option_is_alt
        return nil
      end

      text = chars
      # Alt means "not text" here, and functional keys other than the
      # keypad's text keys produce none (their characters are private
      # use placeholders).
      text = nil if option_is_alt
      text = nil if functional && !KEYPAD_TEXT_KEYS.include?(functional)

      KittyKeyboard::Key.new(
        codepoint: functional ? nil : unshifted[0]&.ord,
        functional: functional,
        shifted: (shifted[0]&.ord unless functional || shifted.empty?),
        base: (KittyKeyboard.base_layout_codepoint(key_code) unless functional),
        text: text,
        mods: self.class.kitty_modifiers(flags, Echoes.config.option_as_alt),
        event: event
      )
    end

    # --- IME (Input Method Editor) callbacks ---

    def ime_insert_text(text_ptr)
      text = nsstring_from_input(text_ptr)
      @marked_text = nil
      return if text.empty?

      tab = current_tab
      return unless tab
      pane = tab.active_pane
      return unless pane
      # Text the input method composed has no key behind it; a program
      # reporting all keys with associated text gets it as key 0.
      kflags = pane.screen.keyboard_flags
      if kflags != 0
        seq = KittyKeyboard.encode(KittyKeyboard::Key.new(text: text, mods: 0, event: :press), kflags)
        if seq.is_a?(String)
          pane.write_input(seq)
          return
        end
      end
      pane.write_input(text)
    rescue Errno::EIO, IOError
      close_tab(@active_tab)
    end

    def ime_do_command
      return unless @current_event

      tab = current_tab
      return unless tab
      pane = tab.active_pane
      return unless pane
      event_ptr = @current_event
      flags = ObjC::MSG_RET_L.call(event_ptr, ObjC.sel('modifierFlags'))
      chars_ns = ObjC::MSG_PTR.call(event_ptr, ObjC.sel('characters'))
      chars = ObjC.to_ruby_string(chars_ns)
      chars_ns2 = ObjC::MSG_PTR.call(event_ptr, ObjC.sel('charactersIgnoringModifiers'))
      chars2 = ObjC.to_ruby_string(chars_ns2)

      numpad = (flags & ObjC::NSEventModifierFlagNumericPad) != 0
      actual = chars.empty? ? chars2 : chars
      pane.write_input(map_special_keys(actual, pane.screen.application_cursor_keys?, app_keypad: numpad && pane.screen.application_keypad))
    rescue Errno::EIO, IOError
      close_tab(@active_tab)
    end

    def ime_set_marked_text(text_ptr, _sel_loc, _sel_len)
      text = nsstring_from_input(text_ptr)

      if text.empty?
        @marked_text = nil
      else
        @marked_text = text
      end

      ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
    end

    def ime_unmark_text
      @marked_text = nil
      ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
    end

    def ime_has_marked_text
      @marked_text ? 1 : 0
    end

    # --- IME candidate-window positioning via message forwarding ---
    #
    # firstRectForCharacterRange:actualRange: returns NSRect (4 doubles).
    # Fiddle::Closure can't model a struct return — only single-register
    # scalar returns. Without a real implementation, AppKit reads the
    # rect from v0..v3 with only v0 set to our scalar return value, so
    # the IME sees a garbage rect and either positions the candidate
    # window off-screen or suppresses it entirely.
    #
    # The workaround: don't implement the selector directly; let it
    # fall through to forwardInvocation:. Inside forward_invocation we
    # pack four doubles into an NSRect-sized buffer and hand it to
    # NSInvocation.setReturnValue:, which handles the struct ABI for
    # us correctly. methodSignatureForSelector: is the gateway that
    # tells the runtime to use the forwarding path.
    IME_FORWARDED_SELECTORS = ['firstRectForCharacterRange:actualRange:', 'markedRange', 'selectedRange'].freeze
    FIRST_RECT_SIG = '{CGRect={CGPoint=dd}{CGSize=dd}}@:{_NSRange=QQ}^{_NSRange=QQ}'.freeze
    NSRANGE_RETURN_SIG = '{_NSRange=QQ}@:'.freeze
    NS_NOT_FOUND = 0x7FFFFFFFFFFFFFFF

    def method_signature_for_selector(self_ptr, sel)
      name = sel_name_string(sel)
      sig = case name
            when 'firstRectForCharacterRange:actualRange:' then FIRST_RECT_SIG
            when 'markedRange', 'selectedRange' then NSRANGE_RETURN_SIG
            end
      if sig
        return ObjC::MSG_PTR_1.call(
          ObjC.cls('NSMethodSignature'),
          ObjC.sel('signatureWithObjCTypes:'),
          Fiddle::Pointer[sig.b])
      end
      # Default: defer to whatever the runtime would have computed
      # from the class's method table. class_getInstanceMethod walks
      # the hierarchy so directly-implemented + inherited methods
      # all resolve.
      self_class = ObjC::MSG_PTR.call(self_ptr, ObjC.sel('class'))
      method = ObjC::ClassGetInstanceMethod.call(self_class, sel)
      return Fiddle::Pointer.new(0) if method.null?
      enc = ObjC::MethodGetTypeEncoding.call(method)
      ObjC::MSG_PTR_1.call(
        ObjC.cls('NSMethodSignature'),
        ObjC.sel('signatureWithObjCTypes:'),
        enc)
    end

    def forward_invocation(_self_ptr, inv)
      sel = ObjC::MSG_PTR.call(inv, ObjC.sel('selector'))
      case sel_name_string(sel)
      when 'firstRectForCharacterRange:actualRange:'
        rect = first_rect_for_marked_text_screen_coords
        buf = Fiddle::Pointer.malloc(32, Fiddle::RUBY_FREE)
        buf[0, 32] = rect.pack('d4')
        ObjC::MSG_VOID_1.call(inv, ObjC.sel('setReturnValue:'), buf)
      when 'markedRange'
        set_nsrange_return(inv, *ime_marked_range)
      when 'selectedRange'
        set_nsrange_return(inv, NS_NOT_FOUND, 0)
      end
    end

    def set_nsrange_return(inv, location, length)
      buf = Fiddle::Pointer.malloc(16, Fiddle::RUBY_FREE)
      buf[0, 16] = [location, length].pack('Q2')
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('setReturnValue:'), buf)
    end

    # The marked (pre-edit) text, when any, starts at 0 and covers
    # its own length; {NSNotFound, 0} otherwise.
    def ime_marked_range
      @marked_text && !@marked_text.empty? ? [0, @marked_text.length] : [NS_NOT_FOUND, 0]
    end

    def responds_to_selector?(self_ptr, sel)
      name = sel_name_string(sel)
      return 1 if IME_FORWARDED_SELECTORS.include?(name)
      self_class = ObjC::MSG_PTR.call(self_ptr, ObjC.sel('class'))
      method = ObjC::ClassGetInstanceMethod.call(self_class, sel)
      method.null? ? 0 : 1
    end

    def sel_name_string(sel)
      ptr = ObjC::SelGetName.call(sel)
      ptr.null? ? '' : ptr.to_s
    end

    # Compute the on-screen rect for the marked-text caret, used by
    # the IME to anchor its candidate window. Returns 4 doubles
    # [origin_x, origin_y, width, height] in screen coords. Origin
    # is bottom-left (NSScreen convention, y from bottom).
    #
    # We anchor on the active pane's cursor (the marked text is
    # drawn there, see draw_pane_content). When @marked_text is set,
    # use its measured width so the candidate window aligns with the
    # right edge of the composition; otherwise fall back to a single
    # cell so the IME still has something sensible to anchor on.
    def first_rect_for_marked_text_screen_coords
      return [0.0, 0.0, 0.0, 0.0] unless @view && @window && @tabs && @tabs.any?
      tab = current_tab
      pane = tab&.active_pane
      return [0.0, 0.0, 0.0, 0.0] unless pane

      rect_info = tab.pane_tree.layout(0, 0, @cols, @rows).find { |r| r[:pane] == pane }
      return [0.0, 0.0, 0.0, 0.0] unless rect_info

      cell_w = @cell_width.to_f
      cell_h = @cell_height.to_f
      gy_off = grid_y_offset
      pane_px = rect_info[:x] * cell_w
      pane_py = gy_off + rect_info[:y] * cell_h
      cursor  = pane.screen.cursor
      mx_view = pane_px + cursor.col * cell_w
      my_view = pane_py + cursor.row * cell_h

      width = if @marked_text && !@marked_text.empty?
                @marked_text.each_char.sum { |c| c.ord > 0x7F ? cell_w * 2 : cell_w }
              else
                cell_w
              end

      # View y is flipped (top-origin); NSWindow / NSScreen y is
      # bottom-origin. The rect's BOTTOM in window coords sits at
      # (view_frame_height − rect_bottom_in_view_coords).
      vfh = view_frame_height
      win_x = mx_view
      win_y = vfh - (my_view + cell_h)

      sx, sy = window_to_screen_point(win_x, win_y)
      [sx, sy, width, cell_h]
    end

    # [NSWindow convertPointToScreen:] returns NSPoint (2 doubles).
    # Same trick as event_location / dragging_location uses for the
    # other NSPoint-returning calls — Fiddle can't model the return
    # directly, so go through NSInvocation.
    def window_to_screen_point(x, y)
      sig = ObjC::MSG_PTR_1.call(
        ObjC.cls('NSWindow'),
        ObjC.sel('instanceMethodSignatureForSelector:'),
        ObjC.sel('convertPointToScreen:'))
      inv = ObjC::MSG_PTR_1.call(
        ObjC.cls('NSInvocation'),
        ObjC.sel('invocationWithMethodSignature:'), sig)
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('setSelector:'),
                             ObjC.sel('convertPointToScreen:'))
      arg = Fiddle::Pointer.malloc(16, Fiddle::RUBY_FREE)
      arg[0, 16] = [x, y].pack('dd')
      # setArgument:atIndex: signature is (id, SEL, void*, NSInteger).
      # No existing reusable msgSend variant matches; compose inline.
      set_arg_sig = ObjC.new_msg([ObjC::P, ObjC::P, ObjC::P, ObjC::L], ObjC::V)
      set_arg_sig.call(inv, ObjC.sel('setArgument:atIndex:'), arg, 2)
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('invokeWithTarget:'), @window)
      out = Fiddle::Pointer.malloc(16, Fiddle::RUBY_FREE)
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('getReturnValue:'), out)
      out[0, 16].unpack('dd')
    end

    def timer_fired
      # The SVG rasterizer pumps the default run-loop mode while it
      # waits for WebKit, so this timer can fire from inside a pane's
      # own process_output. Feeding that parser again from here would
      # interleave two byte streams through one state machine (and a
      # nested tick could close the tab mid-dispatch); skip the tick
      # instead, the pty data waits for the next one.
      return if @in_timer_fired
      @in_timer_fired = true
      timer_tick
    ensure
      @in_timer_fired = false
    end

    private def timer_tick
      save_window_state

      @cursor_blink_counter += 1
      blink_toggled = false
      if @cursor_blink_counter >= 30
        @cursor_blink_counter = 0
        @cursor_blink_on = !@cursor_blink_on
        blink_toggled = true
      end

      # close_current_window deletes from @window_states while a tab
      # dies; iterate a snapshot so the window after it isn't skipped.
      @window_states.dup.each do |ws|
        next unless @window_states.include?(ws)
        load_window_state(ws)
        timer_fired_for_window(ws, blink_toggled)
      end
    end

    # Per 60 Hz tick, across a window's panes. Half the frame, so a
    # flooding child still leaves time to draw and handle input.
    OUTPUT_DRAIN_BUDGET_S = 0.008

    private def timer_fired_for_window(ws, blink_toggled)
      need_redraw = false

      # Each pane gets a slice of this tick to drain its output. The
      # parser works byte by byte in Ruby, so a child that writes
      # faster than that (`yes`, `cat /dev/urandom | base64`) would
      # otherwise keep this callback from returning, and with it
      # every keystroke, Ctrl-C included. What isn't read stays in
      # the pty buffer for the next tick.
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + OUTPUT_DRAIN_BUDGET_S

      @tabs.each do |tab|
        tab.panes.each do |pane|
          pane.flush_outbox
          loop do
            data = pane.read_available_output(16384)
            break if data.empty?
            pane.process_output(data)
            need_redraw = true
            break if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
          end
          if need_redraw && pane.screen.title
            tab.title = pane.screen.title if pane == tab.active_pane
            pane.screen.title = nil
          end
        end

        # Clean up dead panes within the tab
        dead_panes = tab.panes.reject(&:alive?)
        dead_panes.each do |dp|
          need_redraw = true if tab.remove_dead_pane(dp)
        end
      end

      # Clean up dead tabs (all panes dead)
      dead = @tabs.reject(&:alive?)
      if dead.any?
        dead.each { |t| t.close }
        @tabs -= dead
        if @tabs.empty?
          save_window_state
          close_current_window
          return
        end
        @active_tab = @active_tab.clamp(0, @tabs.size - 1)
        need_redraw = true
      end

      tab = current_tab
      return unless tab

      # Advance animated images in the active tab's panes. Background
      # tabs pause naturally — their placements only get visited
      # again when the user switches to them, and the elapsed-time
      # check means they resume at the right frame instead of
      # fast-forwarding.
      need_redraw = true if advance_animated_placements(tab)

      # Auto-scroll history when the user is drag-selecting past the
      # top (or bottom) of the visible grid. mouse_dragged sets the
      # direction when the cursor leaves the grid; the gesture-end
      # in mouse_up clears it. One row per tick = 60 rows/s which
      # feels responsive without being uncontrollably fast.
      if @auto_scroll_direction
        case @auto_scroll_direction
        when :up
          new_offset = (tab.scroll_offset + 1).clamp(0, tab.screen.scrollback.size)
        when :down
          new_offset = (tab.scroll_offset - 1).clamp(0, tab.screen.scrollback.size)
        end
        if new_offset != tab.scroll_offset
          tab.scroll_offset = new_offset
          apply_auto_scroll_selection(tab)
          need_redraw = true
        end
      end

      # Check bell on active pane
      active_pane = tab.active_pane
      if active_pane&.screen&.bell
        active_pane.screen.bell = false
        @bell_flash = 3
        need_redraw = true
      elsif @bell_flash > 0
        @bell_flash -= 1
        need_redraw = true
      end

      need_redraw = true if blink_toggled

      # DEC private mode 2026 (synchronized output): when a TUI has
      # opened a sync window with `\e[?2026h`, hold the redraw — even
      # though we've already mutated the cell grid — until the
      # matching `\e[?2026l` arrives. This makes vim/bat/helix bulk
      # repaints land as a single visual frame instead of tearing
      # mid-batch. Dirty rows accumulate across sync ticks; when sync
      # ends, the next tick paints them all at once.
      if tab.panes.any? { |p| p.screen.sync_active }
        save_window_state
        return
      end

      if need_redraw
        ObjC::MSG_VOID_1.call(@window, ObjC.sel('setTitle:'), ObjC.nsstring(tab.title))

        if @bell_flash > 0 || dead&.any? || !tab.pane_tree.single_pane?
          # Bell flash covers the whole window; layout changes need
          # the full repaint. Multi-pane single-cursor-blink would
          # need per-pane cursor-rect invalidation — left as a
          # follow-up; the common single-pane case is the hot one.
          tab.panes.each { |p| p.screen.clear_dirty }
          ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
        else
          # Single pane fast path: invalidate only the rows that
          # actually changed. Cursor blink (and cursor-only moves
          # like arrow keys, which don't mutate any cell content so
          # Screen never marks the row dirty) piggy-back on the
          # cursor's current row, plus the previous row when the
          # cursor jumped between ticks so the old position gets
          # painted over instead of leaving a stale cursor behind.
          screen = active_pane.screen
          dirty = screen.dirty_rows
          screen.clear_dirty
          if active_pane.scroll_offset != 0
            # Scrolled back: screen row r is shown at view row
            # r + scroll_offset, and rows of history above it have no
            # dirty flag of their own, so repaint the whole view.
            ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
          else
            cur_row = screen.cursor.row
            dirty << cur_row
            dirty << @last_cursor_row if @last_cursor_row && @last_cursor_row != cur_row
            if blink_toggled
              # SGR 5 text anywhere on screen flips with the cursor.
              screen.grid.each_with_index { |row, r| dirty << r if row.any?(&:blink) }
            end
            invalidate_dirty_rows(dirty)
          end
        end

        # Cursor was just drawn (or will be on the upcoming
        # AppKit drawRect: tick) at its current position. Stash the
        # row so the NEXT per-row invalidation knows which old row
        # to repaint when the cursor moves.
        @last_cursor_row = active_pane.screen.cursor.row if active_pane
      end

      save_window_state
    end

    # Walk every animated image in `tab`'s panes and bump its
    # current_frame index when enough wall-clock time has passed.
    # Mutates the image hash in place (frame index + last-advance
    # timestamp + clear cached cg_image so the next blit re-extracts
    # from the rep) and pushes the placement's row range onto
    # screen.dirty_rows so the existing single-pane fast path
    # invalidates just those strips. Returns true when at least one
    # advance happened — caller folds that into need_redraw.
    private def advance_animated_placements(tab)
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      advanced = false
      tab.panes.each do |pane|
        screen = pane.screen
        screen.placements.each do |pl|
          img = pl[:image]
          next unless img && img[:animated]
          img[:last_advance_monotonic_s] ||= now
          elapsed  = now - img[:last_advance_monotonic_s]
          duration = img[:frame_durations][img[:current_frame]]
          next unless AnimationTicker.should_advance?(elapsed, duration)

          img[:current_frame] = AnimationTicker.next_frame_index(
            img[:current_frame], img[:frame_count])
          img[:last_advance_monotonic_s] = now
          img[:cg_image] = nil

          first = pl[:anchor_row]
          last  = pl[:anchor_row] + pl[:cell_rows] - 1
          (first..last).each do |r|
            screen.mark_dirty(r) if r >= 0 && r < screen.rows
          end
          advanced = true
        end
      end
      advanced
    end

    def invalidate_dirty_rows(dirty_rows)
      gy_off = grid_y_offset
      width = @cell_width * @cols
      dirty_rows.each do |r|
        next if r < 0 || r >= @rows
        y = gy_off + r * @cell_height
        ObjC::MSG_VOID_RECT.call(@view, ObjC.sel('setNeedsDisplayInRect:'), 0.0, y, width, @cell_height)
      end
    end

    def scroll_wheel(event_ptr)
      tab = current_tab
      return unless tab
      screen = tab.screen

      if screen.mouse_tracking != :off
        delta = ObjC::MSG_RET_D.call(event_ptr, ObjC.sel('deltaY'))
        # Horizontal swipes and trackpad phase begin/end events arrive
        # with deltaY == 0; they are not a scroll down.
        return if delta == 0
        pos = grid_position(event_ptr)
        return unless pos
        row, col = pos
        button = delta > 0 ? 64 : 65  # 64=scroll up, 65=scroll down
        send_mouse_event(tab, button | mouse_modifier_bits(event_ptr), col, row)
        return
      end

      delta = ObjC::MSG_RET_D.call(event_ptr, ObjC.sel('deltaY'))
      tab.scroll_accum += delta

      if tab.scroll_accum.abs >= 1.0
        lines = tab.scroll_accum.to_i
        if screen.using_alt_screen? && screen.alternate_scroll?
          # Alternate scroll: the wheel pages the program (less, man,
          # vim without mouse) instead of showing main-screen history.
          key = lines > 0 ? 'A' : 'B'
          seq = screen.application_cursor_keys? ? "\eO#{key}" : "\e[#{key}"
          tab.write_input(seq * lines.abs)
          tab.scroll_accum -= lines
          return
        end
        tab.scroll_offset += lines
        tab.scroll_offset = tab.scroll_offset.clamp(0, tab.screen.scrollback.size)
        tab.scroll_accum -= lines
        ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
      end
    end

    # Holding Shift (kitty, Ghostty, xterm, Alacritty, WezTerm) or
    # Option (iTerm2) while pressing the left button skips mouse
    # reporting, so text can still be selected while an app (przn,
    # vim with `mouse=a`, …) has reporting turned on.
    MOUSE_REPORT_BYPASS_MODIFIERS = ObjC::NSEventModifierFlagShift | ObjC::NSEventModifierFlagOption

    def self.mouse_report_bypass?(flags, mouse_tracking)
      mouse_tracking != :off && (flags & MOUSE_REPORT_BYPASS_MODIFIERS) != 0
    end

    def mouse_down(event_ptr)
      tab = current_tab
      return unless tab
      click_count = ObjC::MSG_RET_L.call(event_ptr, ObjC.sel('clickCount'))
      flags = ObjC::MSG_RET_L.call(event_ptr, ObjC.sel('modifierFlags'))

      # A click lands in whichever pane is under it; make that pane
      # active first so the rest of the gesture (selection, mouse
      # reports, Cmd+click) addresses its buffer, not the previously
      # active pane's.
      click_x, click_y_in_window = event_location(event_ptr)
      click_y = view_frame_height - click_y_in_window
      if (hit = pane_at_point(tab, click_x, click_y)) && hit != tab.active_pane
        tab.pane_tree.active_pane = hit
        @selection_anchor = nil
        @selection_end = nil
        @selection_word_anchor = nil
      end
      pos = grid_position(event_ptr)
      # Decided once per gesture: the drag and release that follow
      # skip reporting too, even if the modifier is let go mid-drag.
      @mouse_report_bypass = !pos.nil? && self.class.mouse_report_bypass?(flags, tab.screen.mouse_tracking)

      if pos.nil?
        # Outside the grid: only the tab bar reacts (the strip below
        # the last row used to switch tabs too).
        return unless in_tab_bar?(click_y)
        tab_w = (@cell_width * @cols) / @tabs.size
        clicked_tab = (click_x / tab_w).to_i.clamp(0, @tabs.size - 1)
        @active_tab = clicked_tab
        # Record drag intent — mouseDragged checks whether the cursor
        # has moved past a small threshold and, if so, hands the
        # gesture to AppKit's drag session.
        @drag_start_tab_index = clicked_tab
        @drag_start_point     = [click_x, click_y]
      elsif (flags & ObjC::NSEventModifierFlagCommand) != 0 && pos
        # Cmd+click: open hyperlink/URL if the cell has one; otherwise
        # in an embedded pane, recall the command at this prompt row
        # into the input buffer (using OSC 133 marks as the index).
        abs_row, col = pos
        url = hyperlink_at(tab, abs_row, col)
        if url
          open_url(url)
        else
          pane = tab.active_pane
          if pane.embedded?
            mark = pane.screen.find_command_mark_at_row(abs_row)
            if mark && mark[:command_text] && !pane.embedded_shell.running?
              pane.recall_command(mark[:command_text])
            end
          end
        end
      elsif tab.screen.mouse_tracking != :off && !@mouse_report_bypass
        row, col = pos
        send_mouse_event(tab, 0 | mouse_modifier_bits(event_ptr), col, row)  # button 0 = left press
      elsif click_count >= 3
        # Triple-click: if the clicked row falls inside a command's
        # OSC 133 output region, select the whole region (semantic
        # copy). Otherwise fall back to selecting just this one line.
        abs_row, = pos
        region = tab.active_pane&.screen&.output_region_for_row(abs_row)
        if region
          start_row, end_row = region
          @selection_anchor = [start_row, 0]
          @selection_end    = [end_row, @cols - 1]
        else
          @selection_anchor = [abs_row, 0]
          @selection_end    = [abs_row, @cols - 1]
        end
        @selection_word_anchor = nil
      elsif click_count == 2
        # Double-click: select word, and remember the word's bounds so
        # a subsequent drag extends from those bounds (keeping the
        # double-clicked word fully selected) instead of collapsing
        # to character-level from the click point.
        abs_row, col = pos
        row_data = row_at(tab, abs_row)
        if row_data
          bounds = word_boundaries_in_row(row_data, col)
          if bounds
            @selection_anchor = [abs_row, bounds[0]]
            @selection_end = [abs_row, bounds[1]]
            @selection_word_anchor = [abs_row, bounds[0], bounds[1]]
          end
        end
      else
        # Single click: start drag selection
        @selection_anchor = pos
        @selection_end = nil
        @selection_word_anchor = nil
      end

      ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
    end

    DRAG_THRESHOLD_PX = 4

    def mouse_dragged(event_ptr)
      tab = current_tab
      return unless tab

      # Tab-drag intent: if the press landed on the tab bar AND the
      # cursor has moved past a small threshold, hand the gesture to
      # AppKit's drag session. Tested first because the threshold can
      # fire while pos is still nil (cursor still inside the tab bar).
      if @drag_start_tab_index
        cx, cy = event_location(event_ptr)
        sx, sy = @drag_start_point
        if (cx - sx).abs > DRAG_THRESHOLD_PX || (cy - sy).abs > DRAG_THRESHOLD_PX
          tab_index = @drag_start_tab_index
          @drag_start_tab_index = nil
          @drag_start_point     = nil
          start_tab_drag(event_ptr, tab_index)
          return
        end
      end

      # Auto-scroll while drag-selecting past the top (or bottom) of
      # the grid. Detect this BEFORE grid_position's nil bail so the
      # cursor moving above the visible area engages history scroll
      # rather than just freezing the selection. Only active while a
      # selection drag is in progress.
      if @selection_anchor && !@selection_word_anchor &&
         (tab.screen.mouse_tracking == :off || @mouse_report_bypass) && (rect = pane_rect_for(tab, tab.active_pane))
        x, y_in_window = event_location(event_ptr)
        y      = view_frame_height - y_in_window
        # Relative to the active pane's rect, so dragging out of the
        # top of a bottom split scrolls that pane's history.
        pane_y = y - grid_y_offset - rect[:y] * @cell_height
        col    = ((x / @cell_width).to_i - rect[:x]).clamp(0, rect[:w] - 1)
        if pane_y < 0
          @auto_scroll_direction = :up
          @auto_scroll_col       = col
          apply_auto_scroll_selection(tab)
          return
        elsif pane_y >= rect[:h] * @cell_height
          @auto_scroll_direction = :down
          @auto_scroll_col       = col
          apply_auto_scroll_selection(tab)
          return
        else
          @auto_scroll_direction = nil
        end
      end

      pos = grid_position(event_ptr)
      return unless pos

      if !@mouse_report_bypass &&
         (tab.screen.mouse_tracking == :button_event || tab.screen.mouse_tracking == :any_event)
        row, col = pos
        send_mouse_event(tab, 32 | mouse_modifier_bits(event_ptr), col, row)  # 32 = left drag (button 0 + 32)
      elsif @selection_word_anchor
        extend_word_drag_selection(tab, pos)
      else
        @selection_end = pos
      end
      ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
    end

    # Pin @selection_end at the topmost (when scrolling up) or
    # bottommost (when scrolling down) visible row, using the last
    # known column from mouse_dragged. Recomputed every timer tick
    # while the auto-scroll is active so the selection visually
    # extends as new history rolls in.
    private def apply_auto_scroll_selection(tab)
      screen = tab.screen
      scrollback_size = screen.scrollback.size
      visible_row = @auto_scroll_direction == :up ? 0 : (screen.rows - 1)
      abs_row = scrollback_size - tab.scroll_offset + visible_row
      @selection_end = [abs_row, @auto_scroll_col || 0]
      ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
    end

    # When dragging after a double-click, snap each end of the
    # selection to whole-word boundaries — and never let it shrink
    # below the originally double-clicked word. Selection start is
    # min((anchor_word_start), (pointer's word_start)); end is
    # max((anchor_word_end), (pointer's word_end)). If the pointer
    # is sitting on whitespace the "word" at the pointer is just
    # that single cell, so the leading edge extends one char at a
    # time across gaps.
    def extend_word_drag_selection(tab, pointer_pos)
      a_row, a_start, a_end = @selection_word_anchor
      p_row, p_col = pointer_pos
      p_row_data = row_at(tab, p_row)
      p_bounds = p_row_data && word_boundaries_in_row(p_row_data, p_col)
      p_start = p_bounds ? p_bounds[0] : p_col
      p_end   = p_bounds ? p_bounds[1] : p_col

      sel_start =
        if p_row < a_row || (p_row == a_row && p_start < a_start)
          [p_row, p_start]
        else
          [a_row, a_start]
        end
      sel_end =
        if p_row > a_row || (p_row == a_row && p_end > a_end)
          [p_row, p_end]
        else
          [a_row, a_end]
        end
      @selection_anchor = sel_start
      @selection_end    = sel_end
    end

    def mouse_up(event_ptr)
      # Clear tab-drag intent so a click-without-drag doesn't leave
      # stale state for the next mouseDown.
      @drag_start_tab_index = nil
      @drag_start_point     = nil
      # Stop auto-scrolling history into the selection — the gesture
      # is over.
      @auto_scroll_direction = nil
      @auto_scroll_col       = nil
      # A selection gesture: the app never saw the press, so it
      # doesn't get the release either.
      bypass = @mouse_report_bypass
      @mouse_report_bypass = false
      return if bypass

      tab = current_tab
      return unless tab
      return if tab.screen.mouse_tracking == :off || tab.screen.mouse_tracking == :x10

      pos = grid_position(event_ptr)
      return unless pos
      row, col = pos
      send_mouse_event(tab, 3 | mouse_modifier_bits(event_ptr), col, row, release: true)  # 3 = release
    end

    # Pointer-was-hidden + user-shakes-the-mouse path: when the user
    # has hidden the cursor (Cmd+Shift+P) and then can't find it, the
    # OS's own "shake to locate" feature briefly enlarges the system
    # cursor — but ours is hidden, so there's nothing to enlarge. We
    # detect the shake ourselves and unhide so the user gets a
    # cursor to look at. After this fires, @pointer_hidden is reset
    # so re-hiding requires another deliberate Cmd+Shift+P.
    def mouse_moved(event_ptr)
      return unless @pointer_hidden
      @shake_detector ||= ShakeDetector.new
      x, y = event_location(event_ptr)
      t = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      if @shake_detector.observe(t, x, y)
        ObjC::MSG_VOID.call(ObjC.cls('NSCursor'), ObjC.sel('unhide'))
        @pointer_hidden = false
        @shake_detector.reset
      end
    end

    def right_mouse_down(event_ptr)
      tab = current_tab
      return unless tab
      return if tab.screen.mouse_tracking == :off

      pos = grid_position(event_ptr)
      return unless pos
      row, col = pos
      send_mouse_event(tab, 2 | mouse_modifier_bits(event_ptr), col, row)  # button 2 = right press
    rescue Errno::EIO, IOError
      close_tab(@active_tab)
    end

    def right_mouse_dragged(event_ptr)
      tab = current_tab
      return unless tab
      return unless tab.screen.mouse_tracking == :button_event || tab.screen.mouse_tracking == :any_event

      pos = grid_position(event_ptr)
      return unless pos
      row, col = pos
      send_mouse_event(tab, 34 | mouse_modifier_bits(event_ptr), col, row)  # 34 = right drag (button 2 + 32)
    rescue Errno::EIO, IOError
      close_tab(@active_tab)
    end

    def right_mouse_up(event_ptr)
      tab = current_tab
      return unless tab
      return if tab.screen.mouse_tracking == :off || tab.screen.mouse_tracking == :x10

      pos = grid_position(event_ptr)
      return unless pos
      row, col = pos
      send_mouse_event(tab, 3 | mouse_modifier_bits(event_ptr), col, row, release: true)
    rescue Errno::EIO, IOError
      close_tab(@active_tab)
    end

    def other_mouse_down(event_ptr)
      tab = current_tab
      return unless tab
      return if tab.screen.mouse_tracking == :off

      pos = grid_position(event_ptr)
      return unless pos
      row, col = pos
      send_mouse_event(tab, 1 | mouse_modifier_bits(event_ptr), col, row)  # button 1 = middle press
    rescue Errno::EIO, IOError
      close_tab(@active_tab)
    end

    def other_mouse_dragged(event_ptr)
      tab = current_tab
      return unless tab
      return unless tab.screen.mouse_tracking == :button_event || tab.screen.mouse_tracking == :any_event

      pos = grid_position(event_ptr)
      return unless pos
      row, col = pos
      send_mouse_event(tab, 33 | mouse_modifier_bits(event_ptr), col, row)  # 33 = middle drag (button 1 + 32)
    rescue Errno::EIO, IOError
      close_tab(@active_tab)
    end

    def other_mouse_up(event_ptr)
      tab = current_tab
      return unless tab
      return if tab.screen.mouse_tracking == :off || tab.screen.mouse_tracking == :x10

      pos = grid_position(event_ptr)
      return unless pos
      row, col = pos
      send_mouse_event(tab, 3 | mouse_modifier_bits(event_ptr), col, row, release: true)
    rescue Errno::EIO, IOError
      close_tab(@active_tab)
    end

    def handle_resize(w, h)
      tbh = tab_bar_height
      grid_height = h - tbh

      new_cols = (w / @cell_width).to_i
      new_rows = (grid_height / @cell_height).to_i
      new_cols = 1 if new_cols < 1
      new_rows = 1 if new_rows < 1

      return if new_rows == @rows && new_cols == @cols

      @rows = new_rows
      @cols = new_cols
      @tabs.each { |tab| tab.resize(@rows, @cols) }
    end

    # Re-run handle_resize against the current view frame. Toggling
    # tab_bar_height (when @tabs.size crosses 1↔2) changes the grid
    # area inside an unchanged window, but AppKit's setFrameSize:
    # hook only fires on real frame changes — so call it ourselves
    # so @rows reflows to the new available height.
    def reflow_to_current_view_size
      return unless @view && @cell_width && @cell_height
      _, _, w, h = nsrect_via_invocation(@view, 'frame')
      handle_resize(w, h)
    end

    def window_focus_changed(focused)
      @window_focused = focused
      save_window_state
      ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1) if @view

      tab = current_tab
      pane = tab&.active_pane
      return unless pane&.screen&.focus_reporting?

      seq = focused ? "\e[I" : "\e[O"
      pane.write_input(seq)
    end

    # Switch the active profile (color theme) by name. Releases the
    # current NSColor cache, rebuilds default fg/bg/selection and
    # the 256-color palette from the new profile, and triggers a
    # full repaint so every existing cell picks up the new colors.
    # Per-pane gradient overlays (OSC 7772 bg-* commands) are left
    # alone — those are user-driven decoration, not theme.
    def apply_profile(name)
      profile = Echoes.config.all_profiles[name.to_s]
      return unless profile
      @active_profile = profile

      ObjC.release(@default_fg)        if @default_fg
      ObjC.release(@default_bg)        if @default_bg
      ObjC.release(@selection_color)   if @selection_color
      ObjC.release(@cursor_ns_color)   if @cursor_ns_color
      @colors&.each_value { |c| ObjC.release(c) }
      release_faint_colors   # keyed by palette colour pointers, which just changed

      @colors = build_color_table
      @default_fg      = make_color(*@active_profile.foreground)
      @default_bg      = make_color(*@active_profile.background)
      @selection_color = make_color(*@active_profile.selection_color)
      @cursor_ns_color = make_color(*@active_profile.cursor_color)
      # Truecolor entries don't depend on the palette, so the cache
      # stays; it is bounded in resolve_color instead.

      @window_states.each do |ws|
        ws[:tabs].each { |tab| tab.panes.each { |p| p.screen.mark_all_dirty } } if ws[:tabs]
        ObjC::MSG_VOID_I.call(ws[:nsview], ObjC.sel('setNeedsDisplay:'), 1) if ws[:nsview]
      end
    end

    # Cmd+/- (and "Reset Font Size") only affects the active window.
    # Font + derived metrics live on the per-window state hash now,
    # so other Echoes windows keep whatever size they had. The
    # persisted Preferences value still tracks the last change so
    # newly-opened windows next session start at that size.
    def update_font(new_size, persist: true)
      @font_size = new_size
      Preferences.set_double(:font_size, new_size) if persist
      old_font = @font
      old_bold = @bold_font
      old_tab  = @tab_font
      @font = ObjC.retain(create_nsfont(@font_size))
      @bold_font = ObjC.retain(create_bold_nsfont(@font))
      @tab_font  = ObjC.retain(create_nsfont(tab_font_size))
      ObjC.release(old_font) if old_font
      ObjC.release(old_bold) if old_bold
      ObjC.release(old_tab)  if old_tab
      @font_cache.each_value { |f| ObjC.release(f) unless f.to_i == old_font&.to_i }
      @font_cache = {}
      @font_y_offset_cache = {}
      @italic_font_cache&.each_value { |f| ObjC.release(f) }
      @italic_font_cache = {}
      update_cell_metrics

      return unless @window
      style_mask = ObjC::MSG_RET_L.call(@window, ObjC.sel('styleMask'))
      if (style_mask & ObjC::NSWindowStyleMaskFullScreen) != 0
        # The window can't grow or shrink to fit; refit rows/cols to
        # the view instead, or the grid no longer matches the cell size.
        _, _, vw, vh = nsrect_via_invocation(@view, 'frame')
        handle_resize(vw, vh)
      else
        win_width  = @cell_width * @cols
        win_height = tab_bar_height + @cell_height * @rows
        ObjC::MSG_VOID_2D.call(@window, ObjC.sel('setContentSize:'), win_width, win_height)
      end
      ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
      save_window_state
    end

    def perform_drag_operation(sender)
      pb = ObjC::MSG_PTR.call(sender, ObjC.sel('draggingPasteboard'))

      # Our private tab-drag type takes precedence — the user is
      # moving a tab, not pasting a file.
      tab_type = ObjC.nsstring(ObjC::EchoesPasteboardTypeTab)
      tab_type_array = ObjC::MSG_PTR_1.call(ObjC.cls('NSArray'),
        ObjC.sel('arrayWithObject:'), tab_type)
      avail = ObjC::MSG_PTR_1.call(pb, ObjC.sel('availableTypeFromArray:'),
        tab_type_array)
      unless avail.null?
        token = ObjC::MSG_PTR_1.call(pb, ObjC.sel('stringForType:'), tab_type)
        return handle_tab_drop(sender, ObjC.to_ruby_string(token))
      end

      # Fall through to the file-URL path.
      str = self.class.file_paths_from_pasteboard(pb)
      return false if str.nil?

      pane = current_tab.active_pane
      if pane.screen.bracketed_paste_mode?
        pane.write_input("\e[200~")
        pane.write_input(str)
        pane.write_input("\e[201~")
      else
        pane.write_input(str)
      end
      true
    rescue Errno::EIO, IOError
      false
    end

    # Resolve a tab-drag token, look up source & target window-states,
    # splice via transfer_tab, and close the source window if its
    # last tab moved away. Both windows redraw on success.
    def handle_tab_drop(sender, token)
      parsed = decode_tab_drag_token(token)
      return false unless parsed
      src_view_ptr, src_index = parsed

      src_ws = @view_to_ws[src_view_ptr]
      target_ws = @view_to_ws[@view.to_i]
      return false unless src_ws && target_ws

      # Compute insertion index from the destination view's cursor —
      # the same calculation update_drag_target did during hover. We
      # recompute rather than trusting @drag_insertion_index because
      # the user may have crossed back outside the bar between the
      # last move event and the drop.
      dx, dy_window = dragging_location(sender)
      dy = view_frame_height - dy_window
      tbh = tab_bar_height
      bar_y = tab_bar_y
      if tbh > 0 && dy >= bar_y && dy < bar_y + tbh
        tab_w = (@cell_width * @cols).to_f / @tabs.size
        dst_index = compute_drop_index(dx, tab_w, @tabs.size)
      else
        # Drop landed in the grid area of the target window — treat as
        # append. (Tear-out outside any window is handled separately
        # by the source's endedAtPoint callback.)
        dst_index = target_ws[:tabs].size
      end

      moved = transfer_tab(src_ws, src_index, target_ws, dst_index)
      clear_drag_target
      # Source-side stash was set by start_tab_drag; the gesture is
      # resolved, so clear it.
      src_ws.delete(:dragging_tab_index)
      return true unless moved

      # target_ws is the live current-view ws (we set it from
      # @view_to_ws[@view.to_i] above). transfer_tab updated the
      # saved-state form (ws[:active_tab]); we still need to mirror
      # it into the live @active_tab ivar so the on-screen active
      # tab actually follows the dropped tab. Without this, the
      # window keeps showing whatever was active before the drop.
      @active_tab = target_ws[:active_tab]

      # If source emptied, close that window. close_current_window
      # operates on the currently-active view, so switch to the
      # source view first, then switch back.
      if src_ws[:tabs].empty? && src_ws[:nsview] && src_view_ptr != @view.to_i
        save_window_state
        load_window_state(src_ws)
        close_current_window
        load_window_state(target_ws)
      end

      # Redraw both views. The target view is @view; mark the source
      # view's NSView too (no-op if it was just closed above).
      ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
      if src_ws != target_ws && src_ws[:nsview] && !src_ws[:tabs].empty?
        ObjC::MSG_VOID_I.call(src_ws[:nsview], ObjC.sel('setNeedsDisplay:'), 1)
      end
      true
    end

    def self.file_paths_from_pasteboard(pb)
      nsurl_class = ObjC.cls('NSURL')
      class_array = ObjC::MSG_PTR_1.call(ObjC.cls('NSArray'), ObjC.sel('arrayWithObject:'), nsurl_class)
      urls = ObjC::MSG_PTR_2.call(pb, ObjC.sel('readObjectsForClasses:options:'), class_array, Fiddle::Pointer.new(0))
      return nil if urls.null?

      count = ObjC::MSG_RET_L.call(urls, ObjC.sel('count'))
      return nil if count == 0

      paths = count.times.map do |i|
        url = ObjC::MSG_PTR_L.call(urls, ObjC.sel('objectAtIndex:'), i)
        ns_path = ObjC::MSG_PTR.call(url, ObjC.sel('path'))
        ObjC.to_ruby_string(ns_path).shellescape
      end
      paths.join(' ')
    end

    private

    def open_new_window
      save_window_state
      # Allocate a fresh @font / @bold_font / @tab_font set (and reset
      # the per-window font caches) so this window owns its own retain.
      # On Cmd+N at runtime the previous window keeps its existing
      # retains via the ws hash; we leak the GUI ivar references but
      # the previous ws still holds them. update_font's release path
      # only affects this window from here on.
      create_fonts

      # Create tab
      tab = Tab.new(command: @command, rows: @rows, cols: @cols, embedded: embedded_mode?)
      tab.title = "Shell"
      tab.panes.each { |pane| wire_screen_handlers(pane) }

      # Build window and view in locals — DO NOT touch @window / @view yet.
      # makeKeyAndOrderFront: below fires NSWindowDidResignKeyNotification on
      # the previously-key window synchronously; that handler calls
      # activate_for_view, which would mutate @view mid-construction and
      # corrupt the window-state mapping. Keeping the new pointers in locals
      # lets the focus handler operate on the OLD window's state safely.
      win_width = @cell_width * @cols
      win_height = @cell_height * @rows
      new_window = ObjC::MSG_PTR.call(ObjC.cls('NSWindow'), ObjC.sel('alloc'))
      new_window = ObjC::MSG_PTR_RECT_L_L_I.call(
        new_window, ObjC.sel('initWithContentRect:styleMask:backing:defer:'),
        0.0, 0.0, win_width, win_height,
        ObjC::NSWindowStyleMaskDefault,
        ObjC::NSBackingStoreBuffered,
        0
      )
      ObjC::MSG_VOID_1.call(new_window, ObjC.sel('setTitle:'), ObjC.nsstring(Echoes.config.window_title))
      ObjC::MSG_VOID_L.call(new_window, ObjC.sel('setCollectionBehavior:'), 1 << 7)
      # Required for mouseMoved: to fire on the content view. Used by
      # the shake-to-find-pointer detector (see #mouse_moved); without
      # this, AppKit only delivers move events while a button is held.
      ObjC::MSG_VOID_I.call(new_window, ObjC.sel('setAcceptsMouseMovedEvents:'), 1)

      new_view = ObjC::MSG_PTR.call(@view_class, ObjC.sel('alloc'))
      new_view = ObjC::MSG_PTR_RECT.call(
        new_view, ObjC.sel('initWithFrame:'),
        0.0, 0.0, win_width, win_height
      )

      # Register for file drag-and-drop and the Echoes tab-drag type
      # so the window accepts both Finder file drops and tabs dragged
      # from any other Echoes window.
      register_drag_types(new_view)

      # Connect view to window and show it. makeKeyAndOrderFront: triggers a
      # focus_lost handler on the prior key window that may call
      # activate_for_view; using locals here keeps it from mutating @view.
      ObjC::MSG_VOID_1.call(new_window, ObjC.sel('setContentView:'), new_view)
      ObjC::MSG_VOID_1.call(new_window, ObjC.sel('makeKeyAndOrderFront:'), @app)
      ObjC::MSG_VOID_1.call(new_window, ObjC.sel('makeFirstResponder:'), new_view)
      ObjC::MSG_VOID_I.call(@app, ObjC.sel('activateIgnoringOtherApps:'), 1)
      ObjC::MSG_VOID.call(new_window, ObjC.sel('center'))
      # Cocoa-managed cross-launch frame persistence: if a saved frame
      # exists for this name, AppKit moves the window to it (overriding
      # the `center` we just did) and auto-saves on later resize/move.
      ObjC::MSG_VOID_1.call(new_window, ObjC.sel('setFrameAutosaveName:'),
                            ObjC.nsstring('echoes.main'))

      # Focus notification observers (target the new view + new window)
      nc = ObjC::MSG_PTR.call(ObjC.cls('NSNotificationCenter'), ObjC.sel('defaultCenter'))
      ObjC::MSG_VOID_4.call(nc, ObjC.sel('addObserver:selector:name:object:'),
        new_view, ObjC.sel('windowDidBecomeKey:'),
        ObjC.nsstring('NSWindowDidBecomeKeyNotification'), new_window)
      ObjC::MSG_VOID_4.call(nc, ObjC.sel('addObserver:selector:name:object:'),
        new_view, ObjC.sel('windowDidResignKey:'),
        ObjC.nsstring('NSWindowDidResignKeyNotification'), new_window)
      ObjC::MSG_VOID_4.call(nc, ObjC.sel('addObserver:selector:name:object:'),
        new_view, ObjC.sel('windowWillClose:'),
        ObjC.nsstring('NSWindowWillCloseNotification'), new_window)
      # The red close button would otherwise release the NSWindow
      # while @window_states still points at it, and the next timer
      # tick would message the freed object. Keep it alive; the
      # windowWillClose: observer does the bookkeeping.
      ObjC::MSG_VOID_I.call(new_window, ObjC.sel('setReleasedWhenClosed:'), 0)
      ObjC::MSG_VOID_1.call(new_window, ObjC.sel('setDelegate:'), new_view)

      # Now adopt the new window/view as the active state
      @window = new_window
      @view = new_view
      @tabs = [tab]
      @active_tab = 0
      @search_mode = false
      @search_query = +""
      @search_matches = []
      @search_index = -1
      @search_regex_mode = false
      @search_case_insensitive = false
      @bell_flash = 0
      @marked_text = nil
      @current_event = nil
      @selection_anchor = nil
      @selection_end = nil
      @drag_start_tab_index = nil
      @drag_start_point = nil
      @drag_insertion_index = nil
      @last_cursor_row = nil
      @auto_scroll_direction = nil
      @auto_scroll_col = nil
      @window_focused = true

      # Register window state
      ws = {}
      @window_states << ws
      @view_to_ws[@view.to_i] = ws
      save_window_state

      # setFrameAutosaveName: above may have restored a window
      # frame larger than the config-sized initial frame; our
      # setFrameSize: hook ran handle_resize at that moment, which
      # updated @rows/@cols but no-op'd the tab loop because @tabs
      # was still empty. Sync the just-created tab to the current
      # window dimensions now that it's in @tabs. Idempotent when
      # the saved frame matches the config (or doesn't exist).
      @tabs.each { |tab| tab.resize(@rows, @cols) }
    end

    def select_all
      tab = current_tab
      return unless tab
      screen = tab.screen
      total = screen.scrollback.size + screen.rows
      @selection_anchor = [0, 0]
      @selection_end = [total - 1, screen.cols - 1]
      ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
    end

    def copy_to_clipboard
      sr, sc, er, ec = selection_range
      return unless sr

      text = selected_text_from_buffer(sr, sc, er, ec)
      return if text.empty?

      pb = ObjC::MSG_PTR.call(ObjC.cls('NSPasteboard'), ObjC.sel('generalPasteboard'))
      ObjC::MSG_PTR.call(pb, ObjC.sel('clearContents'))
      ObjC::MSG_PTR_2.call(pb, ObjC.sel('setString:forType:'), ObjC.nsstring(text), ObjC::NSPasteboardTypeString)
    end

    # Native macOS completion popup. Called from `key_down` when Tab
    # is pressed in an embedded pane and there are 2+ candidates. Builds
    # an NSMenu of items (one per candidate, tagged with the index),
    # anchors it under the cursor cell, and presents it. Selection
    # fires `completionPicked:` on the view, which routes to
    # `completion_picked` below.
    def show_completion_popup(pane, req)
      candidates = req[:candidates]
      menu = ObjC::MSG_PTR.call(ObjC.cls('NSMenu'), ObjC.sel('alloc'))
      menu = ObjC::MSG_PTR_1.call(menu, ObjC.sel('initWithTitle:'), ObjC.nsstring('completion'))
      candidates.each_with_index do |cand, i|
        item = ObjC::MSG_PTR.call(ObjC.cls('NSMenuItem'), ObjC.sel('alloc'))
        item = ObjC::MSG_PTR_3.call(item, ObjC.sel('initWithTitle:action:keyEquivalent:'),
          ObjC.nsstring(cand), ObjC.sel('completionPicked:'), ObjC.nsstring(''))
        ObjC::MSG_VOID_L.call(item, ObjC.sel('setTag:'), i)
        ObjC::MSG_VOID_1.call(menu, ObjC.sel('addItem:'), item)
      end

      @completion_state = {pane: pane, word_start: req[:word_start], candidates: candidates}
      x, y = completion_anchor_point(pane)
      ObjC::MSG_VOID_1_PT_1.call(menu, ObjC.sel('popUpMenuPositioningItem:atLocation:inView:'),
        Fiddle::Pointer.new(0), x, y, @view)
    end

    # NSPoint (in flipped view coords) of the cell *just below* the
    # current cursor row of the active pane, so the popup appears under
    # the cursor without occluding it. The pane's own (x,y) within the
    # tabbed view layout is included so splits land in the right spot.
    def completion_anchor_point(pane)
      tab = current_tab
      gy_off = grid_y_offset
      pane_rects = tab.pane_tree.layout(0, 0, @cols, @rows)
      rect = pane_rects.find { |r| r[:pane] == pane }
      return [0.0, gy_off] unless rect

      cursor = pane.screen.cursor
      x = (rect[:x] + cursor.col) * @cell_width
      y = gy_off + (rect[:y] + cursor.row + 1) * @cell_height
      [x, y]
    end

    # Action callback for an NSMenuItem in the completion popup. Reads
    # the sender's tag, looks up the chosen candidate, and asks the
    # pane to splice it into the input buffer.
    # Public — invoked from the @completion_picked_closure with an
    # explicit receiver (`gui.completion_picked(sender)`); the rest of
    # this section's helpers are private (called from inside the class).
    public def completion_picked(sender)
      state = @completion_state
      return unless state
      tag = ObjC::MSG_RET_L.call(sender, ObjC.sel('tag'))
      cand = state[:candidates][tag]
      return unless cand
      state[:pane].apply_completion(word_start: state[:word_start], completion: cand)
      ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
    ensure
      @completion_state = nil
    end

    # Show an NSOpenPanel for the user to pick a file to load into a
    # Editor pane. Returns the chosen path as a String, or nil if
    # the user canceled. Only single-file selection; directories not
    # accepted.
    def prompt_for_file_to_edit
      panel = ObjC::MSG_PTR.call(ObjC.cls('NSOpenPanel'), ObjC.sel('openPanel'))
      ObjC::MSG_VOID_I.call(panel, ObjC.sel('setCanChooseFiles:'), 1)
      ObjC::MSG_VOID_I.call(panel, ObjC.sel('setCanChooseDirectories:'), 0)
      ObjC::MSG_VOID_I.call(panel, ObjC.sel('setAllowsMultipleSelection:'), 0)

      # Open the dialog at the active pane's pwd (from OSC 7) so the
      # user lands at the directory they're shelling in. Fall back to
      # Echoes' own pwd when the pane hasn't announced a cwd or it
      # doesn't resolve locally.
      start_dir = self.class.pane_local_cwd(current_tab&.active_pane) || Dir.pwd
      if start_dir
        url = ObjC::MSG_PTR_1.call(ObjC.cls('NSURL'), ObjC.sel('fileURLWithPath:'),
                                   ObjC.nsstring(start_dir))
        ObjC::MSG_VOID_1.call(panel, ObjC.sel('setDirectoryURL:'), url)
      end

      result = ObjC::MSG_RET_L.call(panel, ObjC.sel('runModal'))
      return nil unless result == 1  # NSModalResponseOK
      url = ObjC::MSG_PTR.call(panel, ObjC.sel('URL'))
      return nil if url.null?
      path_ns = ObjC::MSG_PTR.call(url, ObjC.sel('path'))
      ObjC.to_ruby_string(path_ns)
    end

    # Curated allowlist of env vars to surface in the About panel —
    # locale, paths, and Echoes/Ruby-runtime knobs. Deliberately
    # NOT a full `ENV` dump: that would leak API keys, tokens,
    # AWS creds, etc. into anything the user screenshots.
    ABOUT_PANEL_ENV_KEYS = %w[
      LANG LC_ALL LC_CTYPE
      TERM SHELL HOME USER PWD
      PATH
      RBENV_VERSION RBENV_ROOT
      BUNDLE_GEMFILE GEM_HOME GEM_PATH
      ECHOES_EMBED ECHOES_HELPER_NO_RC
    ].freeze

    # Custom About panel: Cocoa's standard panel pulls name/version/icon
    # from Info.plist; we extend it with a Credits string showing the
    # Ruby runtime info (version, executable, platform), the
    # bundled-sibling versions (Echoes / rubish / rvim), and a
    # curated set of env vars (see ABOUT_PANEL_ENV_KEYS) so a user
    # can tell at a glance which interpreter and which environment
    # the running .app is wired to.
    def show_about_panel
      lines = [
        "Ruby #{RUBY_VERSION}p#{RUBY_PATCHLEVEL} (#{RUBY_PLATFORM})",
        RbConfig.ruby,
        '',
        "Echoes #{Echoes::VERSION}",
      ]
      lines << "rubish #{Rubish::VERSION}" if defined?(Rubish::VERSION)
      lines << "rvim #{Rvim::VERSION}"     if defined?(Rvim::VERSION)

      env_lines = ABOUT_PANEL_ENV_KEYS.filter_map do |k|
        v = ENV[k]
        v && !v.empty? ? "#{k}=#{v}" : nil
      end
      unless env_lines.empty?
        lines << ''
        lines << 'Environment:'
        lines.concat(env_lines)
      end

      credits_str = lines.join("\n")

      ns_credits = ObjC.nsstring(credits_str)
      attr_alloc = ObjC::MSG_PTR.call(ObjC.cls('NSAttributedString'), ObjC.sel('alloc'))
      attr_str   = ObjC::MSG_PTR_1.call(attr_alloc, ObjC.sel('initWithString:'), ns_credits)

      # Without ApplicationName/Version, Cocoa picks up the running
      # process name ("ruby" — the interpreter the launcher exec'd
      # into) and the generic Ruby folder icon. Override with our
      # bundle values so the panel reads "Echoes 0.1.0".
      options = ObjC.nsdict(
        ObjC.nsstring('ApplicationName')    => ObjC.nsstring('Echoes'),
        ObjC.nsstring('ApplicationVersion') => ObjC.nsstring(Echoes::VERSION),
        ObjC.nsstring('Credits')            => attr_str,
      )
      ObjC::MSG_VOID_1.call(@app, ObjC.sel('orderFrontStandardAboutPanelWithOptions:'), options)
    end

    def handle_clipboard(action, text)
      pb = ObjC::MSG_PTR.call(ObjC.cls('NSPasteboard'), ObjC.sel('generalPasteboard'))
      case action
      when :set
        ObjC::MSG_PTR.call(pb, ObjC.sel('clearContents'))
        ObjC::MSG_PTR_2.call(pb, ObjC.sel('setString:forType:'), ObjC.nsstring(text), ObjC::NSPasteboardTypeString)
        nil
      when :get
        # An OSC 52 query. Whatever printed to the pane asked for the
        # pasteboard, so gate it; a refused read answers with an empty
        # clipboard rather than silence so the asker doesn't hang.
        allowed =
          case Echoes.config.clipboard_read
          when :allow then true
          when :ask   then confirm_dialog("A program in this terminal wants to read the clipboard.",
                                          "Set clipboard_read :allow or :deny in echoes.conf to skip this dialog.",
                                          'Allow')
          else false
          end
        return '' unless allowed
        ns_str = ObjC::MSG_PTR_1.call(pb, ObjC.sel('stringForType:'), ObjC::NSPasteboardTypeString)
        return '' if ns_str.null?
        ObjC.to_ruby_string(ns_str)
      end
    end

    def paste_from_clipboard
      pb = ObjC::MSG_PTR.call(ObjC.cls('NSPasteboard'), ObjC.sel('generalPasteboard'))
      ns_str = ObjC::MSG_PTR_1.call(pb, ObjC.sel('stringForType:'), ObjC::NSPasteboardTypeString)
      return if ns_str.null?

      str = self.class.sanitize_paste(ObjC.to_ruby_string(ns_str))
      return if str.empty?

      pane = current_tab.active_pane
      if pane.screen.bracketed_paste_mode?
        pane.write_input("\e[200~")
        pane.write_input(str)
        pane.write_input("\e[201~")
      else
        pane.write_input(str)
      end
    rescue Errno::EIO, IOError
    end

    # Pasted text goes to the child as if typed, so control bytes in
    # it act as keystrokes. Drop everything but tab and the line
    # ending (ESC in particular: a clipboard holding `\e[201~` would
    # end bracketed paste early and run what follows), and send each
    # newline as CR, which is what the Return key sends.
    def self.sanitize_paste(str)
      str.gsub("\r\n", "\r").tr("\n", "\r")
         .gsub(/\e\[[\x30-\x3F]*[\x20-\x2F]*[\x40-\x7E]/, '')   # whole CSI sequences
         .gsub(/\e\][^\a\e]*(?:\a|\e\\)?/, '')                    # whole OSC sequences
         .gsub(/[\x00-\x08\x0A-\x0C\x0E-\x1F\x7F\u0080-\u009F]/, '')
    end

    # Re-blit one Screen#placements entry. Pixel coords are
    # recomputed every frame from anchor row/col × current cell
    # metrics, so changing the font or resizing the pane needs no
    # placement edit — the next draw picks up the new coords. The
    # decoded CGImage is cached on the shared image hash so
    # repeated frames (60Hz tick, dirty-rect refreshes) don't
    # rebuild the bitmap context.
    def blit_kitty_placement(pl, px, py, pane_rows)
      img = pl[:image]
      return unless img && img[:width].to_i > 0 && img[:height].to_i > 0
      return unless img[:animated] || img[:rgba] || img[:cg_image]
      return if pl[:anchor_row] + pl[:cell_rows] <= 0   # fully scrolled off above
      return if pl[:anchor_row] >= pane_rows             # below visible

      unless img[:cg_image]
        if img[:animated]
          # The retained NSBitmapImageRep carries every frame; just
          # park it on the current one and pull its CGImage. The
          # timer nilling img[:cg_image] on frame advance is what
          # triggers this re-fetch — between advances the cached
          # CGImage stays valid for redraws.
          rep = img[:rep]
          return if rep.nil? || rep.null?
          ObjC::MSG_VOID_2.call(rep, ObjC.sel('setProperty:withValue:'),
            ObjC::NSImageCurrentFrame, ObjC.nsnumber_int(img[:current_frame]))
          img[:cg_image] = ObjC::MSG_PTR.call(rep, ObjC.sel('CGImage'))
        else
          rgba_ptr = Fiddle::Pointer.to_ptr(img[:rgba])
          cs = ObjC::CGColorSpaceCreateDeviceRGB.call
          ctx = ObjC::CGBitmapContextCreate.call(
            rgba_ptr, img[:width], img[:height], 8, img[:width] * 4, cs,
            ObjC::KCGImageAlphaPremultipliedLast
          )
          img[:cg_image] = owned_cg_image(ObjC::CGBitmapContextCreateImage.call(ctx))
          ObjC::CGContextRelease.call(ctx)
          ObjC::CGColorSpaceRelease.call(cs)
        end
      end
      cg_image = img[:cg_image]
      return if cg_image.null?

      x = px + pl[:anchor_col] * @cell_width  + pl[:x_off].to_i
      y = py + pl[:anchor_row] * @cell_height + pl[:y_off].to_i
      draw_w = pl[:cell_cols] * @cell_width
      draw_h = pl[:cell_rows] * @cell_height

      ns_ctx = ObjC::MSG_PTR.call(ObjC.cls('NSGraphicsContext'), ObjC.sel('currentContext'))
      cg_ctx = ObjC::MSG_PTR.call(ns_ctx, ObjC.sel('CGContext'))

      ObjC::CGContextSaveGState.call(cg_ctx)
      ObjC::CGContextTranslateCTM.call(cg_ctx, x, y + draw_h)
      ObjC::CGContextScaleCTM.call(cg_ctx, 1.0, -1.0)
      ObjC::CGContextDrawImage.call(cg_ctx, 0.0, 0.0, draw_w, draw_h, cg_image)
      ObjC::CGContextRestoreGState.call(cg_ctx)
    end

    # CGBitmapContextCreateImage copies the pixels into an image we
    # own (Create rule). The image hash it is cached on lives as long
    # as its placement, kitty cache entry or anchor cell does, and
    # nothing else knows when that ends, so tie the CGImageRelease to
    # the pointer's own lifetime: when the hash is collected, so is
    # the bitmap. Animated frames come from the retained rep and are
    # not wrapped.
    def owned_cg_image(ptr)
      return ptr if ptr.null?
      Fiddle::Pointer.new(ptr.to_i, 0, ObjC::CGImageRelease)
    end

    def draw_sixel_image(sixel, x, y, draw_w, draw_h)
      # Cache CGImage on first render
      unless sixel[:cg_image]
        rgba = sixel[:rgba]
        w = sixel[:width]
        h = sixel[:height]

        rgba_ptr = Fiddle::Pointer.to_ptr(rgba)
        color_space = ObjC::CGColorSpaceCreateDeviceRGB.call
        ctx = ObjC::CGBitmapContextCreate.call(
          rgba_ptr, w, h, 8, w * 4, color_space,
          ObjC::KCGImageAlphaPremultipliedLast
        )
        sixel[:cg_image] = owned_cg_image(ObjC::CGBitmapContextCreateImage.call(ctx))
        ObjC::CGContextRelease.call(ctx)
        ObjC::CGColorSpaceRelease.call(color_space)
      end

      cg_image = sixel[:cg_image]
      return if cg_image.null?

      # Get current CGContext
      ns_ctx = ObjC::MSG_PTR.call(ObjC.cls('NSGraphicsContext'), ObjC.sel('currentContext'))
      cg_ctx = ObjC::MSG_PTR.call(ns_ctx, ObjC.sel('CGContext'))

      # Sub-cell pixel offsets (kitty X= / Y=). Both default to 0
      # so legacy callers pay nothing; non-zero values shift the
      # image within its anchor cell for fine alignment.
      ox = sixel[:px_x_offset].to_i
      oy = sixel[:px_y_offset].to_i

      # Draw with flipping (view is flipped, but CGContext draws bottom-up)
      ObjC::CGContextSaveGState.call(cg_ctx)
      ObjC::CGContextTranslateCTM.call(cg_ctx, x + ox, y + oy + draw_h)
      ObjC::CGContextScaleCTM.call(cg_ctx, 1.0, -1.0)
      ObjC::CGContextDrawImage.call(cg_ctx, 0.0, 0.0, draw_w, draw_h, cg_image)
      ObjC::CGContextRestoreGState.call(cg_ctx)
    end

    NSLineBreakByTruncatingTail = 4
    # macOS empirically uses { Left=0, Center=1, Right=2 } at runtime
    # (despite Apple's header comments and several years of doc pages
    # claiming Center=2 / Right=1 for macOS) — verified by setting and
    # rendering with each value against an offscreen bitmap context.
    # Get this wrong and the truncated tab title pins to the right edge.
    NSTextAlignmentCenter       = 1
    # Engage the modern Cocoa typesetter so the paragraph-style
    # alignment + line-break-mode actually take effect; the simple
    # NSString-based draw APIs honor font/color but silently ignore
    # paragraph styles.
    NSStringDrawingUsesLineFragmentOrigin = 1
    NSStringDrawingTruncatesLastVisibleLine = 1 << 5  # 32

    def draw_tab_bar(tbh, ty)
      total_w = @cell_width * @cols
      tab_w = total_w / @tabs.size

      # Bar background — slightly wider than tabs.size * tab_w so the
      # gap on the right (from integer division) is covered.
      ObjC::MSG_VOID.call(@tab_bg, ObjC.sel('setFill'))
      ObjC::NSRectFill.call(0.0, ty, total_w + @cell_width, tbh)

      ns_para = build_tab_paragraph_style
      @tabs.each_with_index do |tab, i|
        paint_one_tab(tab, i * tab_w, ty, tab_w, tbh, i == @active_tab, ns_para)
      end
      ObjC.release(ns_para)

      # Insertion marker: a thin vertical accent strip where the
      # in-flight tab would land if dropped now. Set in
      # update_drag_target while a tab drag is hovering over the bar.
      if @drag_insertion_index
        marker_w = 2.0
        marker_x = (@drag_insertion_index * tab_w) - (marker_w / 2.0)
        accent_color = @cursor_ns_color
        ObjC::MSG_VOID.call(accent_color, ObjC.sel('setFill'))
        ObjC::NSRectFill.call(marker_x, ty, marker_w, tbh)
      end
    end

    # Truncating-tail + center-aligned paragraph style — created once
    # per draw and shared across every tab's attributes dict. Caller
    # owns the +1 retain count and must release.
    def build_tab_paragraph_style
      ns_para = ObjC::MSG_PTR.call(ObjC.cls('NSMutableParagraphStyle'), ObjC.sel('alloc'))
      ns_para = ObjC::MSG_PTR.call(ns_para, ObjC.sel('init'))
      ObjC::MSG_VOID_L.call(ns_para, ObjC.sel('setLineBreakMode:'), NSLineBreakByTruncatingTail)
      ObjC::MSG_VOID_L.call(ns_para, ObjC.sel('setAlignment:'),     NSTextAlignmentCenter)
      ns_para
    end

    # Paint one tab at (x, y) in the current graphics context: bg
    # fill, truncated/centered label, and a bottom accent strip when
    # active. Used both by draw_tab_bar (within the live bar) and by
    # tab_drag_image (against an NSImage's locked-focus context).
    # The per-tab bg fill overdraws the bar-wide fill for the live
    # case — harmless, same color — and stands in for it for the
    # drag-image case where there's no bar.
    def paint_one_tab(tab, x, y, tab_w, tbh, is_active, ns_para)
      ObjC::MSG_VOID.call(@tab_bg, ObjC.sel('setFill'))
      ObjC::NSRectFill.call(x, y, tab_w, tbh)

      pad    = @cell_width * 0.5
      rect_w = [tab_w - 2 * pad, 0.0].max
      title_y = y + (tbh - @tab_font_line_height) / 2.0

      ns_label = ObjC.nsstring(tab.title)
      ns_attrs = ObjC.nsdict({
        ObjC::NSFontAttributeName => @tab_font,
        ObjC::NSForegroundColorAttributeName => is_active ? @tab_fg_active : @tab_fg_inactive,
        ObjC::NSParagraphStyleAttributeName  => ns_para,
      })
      # NSAttributedString draw (vs NSString) — only this path honors
      # the paragraph style's center alignment + truncating-tail mode.
      # See the NSStringDrawing alignment notes earlier in this file.
      attr_str = ObjC::MSG_PTR.call(ObjC.cls('NSAttributedString'), ObjC.sel('alloc'))
      attr_str = ObjC::MSG_PTR_2.call(attr_str,
        ObjC.sel('initWithString:attributes:'), ns_label, ns_attrs)
      ObjC::MSG_VOID_RECT_L_1.call(attr_str,
        ObjC.sel('drawWithRect:options:context:'),
        x + pad, title_y, rect_w, @tab_font_line_height,
        NSStringDrawingUsesLineFragmentOrigin | NSStringDrawingTruncatesLastVisibleLine,
        Fiddle::Pointer.new(0))
      ObjC.release(attr_str)

      if is_active
        accent_color = @cursor_ns_color
        accent_h     = 2.0
        accent_inset = @cell_width * 0.5
        ObjC::MSG_VOID.call(accent_color, ObjC.sel('setFill'))
        ObjC::NSRectFill.call(x + accent_inset, y + tbh - accent_h,
                               tab_w - 2 * accent_inset, accent_h)
      end
    end

    # Build and kick off an AppKit drag session for tab_index. The
    # session is identified on the pasteboard via our private
    # `com.echoes.tab` type carrying a `<view_ptr>:<tab_index>` token,
    # so the destination's performDragOperation: can resolve the
    # source window-state and splice the tab.
    def start_tab_drag(event_ptr, tab_index)
      return unless @view && tab_index >= 0 && tab_index < @tabs.size
      tbh = tab_bar_height
      return if tbh <= 0
      tab_w = (@cell_width * @cols).to_f / @tabs.size
      ty    = tab_bar_y

      token = encode_tab_drag_token(@view.to_i, tab_index)

      pb_item = ObjC::MSG_PTR.call(ObjC.cls('NSPasteboardItem'), ObjC.sel('alloc'))
      pb_item = ObjC::MSG_PTR.call(pb_item, ObjC.sel('init'))
      # setString:forType: returns BOOL — we ignore the return.
      ObjC::MSG_PTR_2.call(pb_item, ObjC.sel('setString:forType:'),
                            ObjC.nsstring(token),
                            ObjC.nsstring(ObjC::EchoesPasteboardTypeTab))

      drag_item = ObjC::MSG_PTR.call(ObjC.cls('NSDraggingItem'), ObjC.sel('alloc'))
      drag_item = ObjC::MSG_PTR_1.call(drag_item, ObjC.sel('initWithPasteboardWriter:'),
                                        pb_item)

      image = tab_drag_image(tab_index)
      ObjC::MSG_VOID_RECT_1.call(drag_item, ObjC.sel('setDraggingFrame:contents:'),
                                  tab_index * tab_w, ty, tab_w, tbh,
                                  image || Fiddle::Pointer.new(0))

      items = ObjC::MSG_PTR_1.call(ObjC.cls('NSArray'),
                                    ObjC.sel('arrayWithObject:'), drag_item)

      # AppKit owns the gesture from here until endedAtPoint:operation:.
      ObjC::MSG_PTR_3.call(@view,
                            ObjC.sel('beginDraggingSessionWithItems:event:source:'),
                            items, event_ptr, @view)

      # Stash on the source window-state so the source-side
      # endedAtPoint:operation: callback (which fires on this view
      # when the session ends) knows which tab was dragged — needed
      # for the tear-out path that has to remove it from @tabs.
      ws = @view_to_ws[@view.to_i]
      ws[:dragging_tab_index] = tab_index if ws

      # Our alloc+init gave us +1; the drag session / pasteboard /
      # array retain internally for their own lifetimes. Drop ours.
      ObjC.release(pb_item)
      ObjC.release(drag_item)
      ObjC.release(image) if image
    end

    # Called from draggingEntered:/draggingUpdated: on the destination
    # view. Inspects the dragging pasteboard, computes a drop-index
    # if the cursor is hovering over the tab bar, and returns the
    # NSDragOperation we'd accept on drop. Triggers a redraw so the
    # insertion-marker line reflects the latest cursor position.
    public def update_drag_target(sender)
      pb = ObjC::MSG_PTR.call(sender, ObjC.sel('draggingPasteboard'))
      type = ObjC.nsstring(ObjC::EchoesPasteboardTypeTab)
      has_tab_type = !ObjC::MSG_PTR_1.call(pb, ObjC.sel('availableTypeFromArray:'),
        ObjC::MSG_PTR_1.call(ObjC.cls('NSArray'), ObjC.sel('arrayWithObject:'), type)
      ).null?

      unless has_tab_type
        # Not our type — fall back to the file-drop behavior so Finder
        # drags keep working.
        clear_drag_target
        return ObjC::NSDragOperationCopy
      end

      dx, dy_window = dragging_location(sender)
      vfh   = view_frame_height
      dy    = vfh - dy_window
      tbh   = tab_bar_height
      bar_y = tab_bar_y
      if tbh <= 0 || dy < bar_y || dy >= bar_y + tbh
        # Cursor isn't over the tab bar — refuse the drop so AppKit
        # shows the "no entry" cursor and the user knows to aim
        # for the bar. (Tear-out path handles drops OUTSIDE the
        # window via the source-side endedAtPoint callback.)
        clear_drag_target
        return ObjC::NSDragOperationNone
      end

      tab_w = (@cell_width * @cols).to_f / @tabs.size
      @drag_insertion_index = compute_drop_index(dx, tab_w, @tabs.size)
      ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
      ObjC::NSDragOperationMove
    end

    def point_in_window?(nswindow, screen_x, screen_y)
      return false if nswindow.nil? || nswindow.null?
      wx, wy, ww, wh = nsrect_via_invocation(nswindow, 'frame')
      screen_x >= wx && screen_x < wx + ww && screen_y >= wy && screen_y < wy + wh
    end

    public def clear_drag_target
      return unless @drag_insertion_index
      @drag_insertion_index = nil
      ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1) if @view
    end

    # Pull NSPoint out of [sender draggingLocation] via NSInvocation —
    # same trick as event_location uses for NSEvent.locationInWindow,
    # because Fiddle can't model a 2-double return directly.
    def dragging_location(sender)
      sender_class = ObjC::MSG_PTR.call(sender, ObjC.sel('class'))
      sig = ObjC::MSG_PTR_1.call(sender_class,
        ObjC.sel('instanceMethodSignatureForSelector:'),
        ObjC.sel('draggingLocation'))
      inv = ObjC::MSG_PTR_1.call(ObjC.cls('NSInvocation'),
        ObjC.sel('invocationWithMethodSignature:'), sig)
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('setSelector:'), ObjC.sel('draggingLocation'))
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('invokeWithTarget:'), sender)
      buf = Fiddle::Pointer.malloc(16, Fiddle::RUBY_FREE)
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('getReturnValue:'), buf)
      buf[0, 16].unpack('dd')
    end

    # Source-side callback fired when AppKit's drag session ends.
    # operation != NSDragOperationNone means some destination
    # accepted the drop (handle_tab_drop already moved the tab) —
    # nothing to do here. operation == NSDragOperationNone means
    # the user dropped outside any drop target, which is our tear-
    # out signal: spawn a new window around the dragged tab and
    # remove it from the source window.
    public def tab_drag_ended(source_view_ptr, screen_x, screen_y, operation)
      src_ws = @view_to_ws[source_view_ptr.to_i]
      return unless src_ws

      tab_index = src_ws.delete(:dragging_tab_index)
      return unless operation == ObjC::NSDragOperationNone
      return unless tab_index && tab_index >= 0 && tab_index < src_ws[:tabs].size
      # NSDragOperationNone also covers Escape and a drop back onto
      # the source window's own grid (its drop target refuses the tab
      # it came from). Neither is a tear-out: a release inside the
      # source window just cancels.
      return if point_in_window?(src_ws[:nswindow], screen_x, screen_y)

      tab = src_ws[:tabs].delete_at(tab_index)
      src_ws[:active_tab] = src_ws[:active_tab].clamp(
        0, [src_ws[:tabs].size - 1, 0].max)

      # Switch @view to the source so open_window_with_tab's
      # save_window_state captures source frame (we read its size
      # to position the new window).
      if @view.to_i != source_view_ptr.to_i
        save_window_state
        load_window_state(src_ws)
      end

      # Open the new window FIRST so close_current_window (if we
      # need it) sees a non-empty @window_states and doesn't
      # terminate the app on a single-tab single-window tear-out.
      open_window_with_tab(tab, at_screen_point: [screen_x, screen_y])

      if src_ws[:tabs].empty?
        # @view now points at the new window; flip back to source
        # and close it.
        save_window_state
        load_window_state(src_ws)
        close_current_window
      end
    rescue StandardError => e
      log_crash(e, context: 'tab_drag_ended')
    end

    # Render a tab snapshot to an NSImage at the tab's live size.
    # Passed as the `contents` of an NSDraggingItem so the user sees
    # the actual tab travel under the cursor during a drag. Returns
    # the NSImage with a +1 retain count; AppKit's drag session
    # retains it internally for the session's lifetime.
    def tab_drag_image(tab_index)
      return nil if tab_index < 0 || tab_index >= @tabs.size
      tbh = tab_bar_height
      return nil if tbh <= 0
      tab_w = (@cell_width * @cols).to_f / @tabs.size

      image = ObjC::MSG_PTR.call(ObjC.cls('NSImage'), ObjC.sel('alloc'))
      image = ObjC::MSG_PTR_2D.call(image, ObjC.sel('initWithSize:'), tab_w, tbh)

      ObjC::MSG_VOID.call(image, ObjC.sel('lockFocus'))
      begin
        ns_para = build_tab_paragraph_style
        paint_one_tab(@tabs[tab_index], 0.0, 0.0, tab_w, tbh,
                      tab_index == @active_tab, ns_para)
        ObjC.release(ns_para)
      ensure
        ObjC::MSG_VOID.call(image, ObjC.sel('unlockFocus'))
      end
      image
    end

    # The active pane's [absolute row, column] under the pointer, or
    # nil outside the grid. Coordinates are pane-local: in a split,
    # window column 50 is column 10 of a pane that starts at column
    # 40, and the row is counted in that pane's scrollback.
    def grid_position(event_ptr)
      tab = current_tab
      return nil unless tab
      x, y_in_window = event_location(event_ptr)
      position_in_active_pane(tab, x, view_frame_height - y_in_window)
    end

    # Pure counterpart of grid_position: `x`/`y` are view points with
    # y measured from the top.
    def position_in_active_pane(tab, x, y)
      rect = pane_rect_for(tab, tab.active_pane)
      return nil unless rect
      grid_y = y - grid_y_offset
      return nil if grid_y < 0 || grid_y >= @rows * @cell_height

      local_col = (x / @cell_width).to_i - rect[:x]
      local_row = (grid_y / @cell_height).to_i - rect[:y]
      col = local_col.clamp(0, rect[:w] - 1)
      visible_row = local_row.clamp(0, rect[:h] - 1)
      pane = tab.active_pane
      abs_row = pane.screen.scrollback.size - pane.scroll_offset + visible_row
      [abs_row, col]
    end

    # The pane whose cell rect contains view point (x, y), or nil in
    # the tab bar / outside the grid.
    def pane_at_point(tab, x, y)
      grid_y = y - grid_y_offset
      return nil if grid_y < 0 || grid_y >= @rows * @cell_height
      col = (x / @cell_width).to_i
      row = (grid_y / @cell_height).to_i
      rect = tab.pane_tree.layout(0, 0, @cols, @rows).find do |r|
        col >= r[:x] && col < r[:x] + r[:w] && row >= r[:y] && row < r[:y] + r[:h]
      end
      rect && rect[:pane]
    end

    def pane_rect_for(tab, pane)
      tab.pane_tree.layout(0, 0, @cols, @rows).find { |r| r[:pane] == pane }
    end

    # Whether view point y (from the top) falls on the tab bar.
    def in_tab_bar?(y)
      tbh = tab_bar_height
      tbh > 0 && y >= tab_bar_y && y < tab_bar_y + tbh
    end

    def selection_range
      return nil unless @selection_anchor && @selection_end

      a_r, a_c = @selection_anchor
      b_r, b_c = @selection_end
      if a_r < b_r || (a_r == b_r && a_c <= b_c)
        [a_r, a_c, b_r, b_c]
      else
        [b_r, b_c, a_r, a_c]
      end
    end

    def toggle_search
      @search_mode = !@search_mode
      if @search_mode
        @search_query = +""
        @search_matches = []
        @search_index = -1
      end
    end

    def search_key_down(event_ptr)
      chars_ns = ObjC::MSG_PTR.call(event_ptr, ObjC.sel('characters'))
      chars = ObjC.to_ruby_string(chars_ns)
      key_code = ObjC::MSG_RET_L.call(event_ptr, ObjC.sel('keyCode'))
      flags = ObjC::MSG_RET_L.call(event_ptr, ObjC.sel('modifierFlags'))

      cmd_held = (flags & ObjC::NSEventModifierFlagCommand) != 0

      case key_code
      when 53 # Escape
        @search_mode = false
        @search_matches = []
      when 36 # Return
        if (flags & ObjC::NSEventModifierFlagShift) != 0
          search_prev
        else
          search_next
        end
      when 51 # Backspace
        @search_query.chop!
        perform_search
      else
        # Cmd+R toggles regex; Cmd+I toggles case-insensitive.
        # Re-run the search live so the user sees results update
        # without having to retype.
        if cmd_held && chars.length == 1
          case chars.downcase
          when 'r'
            @search_regex_mode = !@search_regex_mode
            perform_search
          when 'i'
            @search_case_insensitive = !@search_case_insensitive
            perform_search
          end
        elsif !chars.empty? && chars[0].ord >= 0x20
          @search_query << chars
          perform_search
        end
      end
      ObjC::MSG_VOID_I.call(@view, ObjC.sel('setNeedsDisplay:'), 1)
    end

    def perform_search
      @search_matches = []
      @search_index = -1
      return if @search_query.empty?

      tab = current_tab
      screen = tab.screen
      scrollback = screen.scrollback

      matcher = build_search_matcher(@search_query)
      return unless matcher    # invalid regex → no matches, no crash

      # Search scrollback
      scrollback.each_with_index do |row, abs_row|
        scan_row_for_matches(row, abs_row, matcher)
      end

      # Search grid
      screen.grid.each_with_index do |row, grid_row|
        abs_row = scrollback.size + grid_row
        scan_row_for_matches(row, abs_row, matcher)
      end

      @search_index = @search_matches.size - 1 if @search_matches.any?
      scroll_to_match if @search_index >= 0
    end

    # Returns an object that responds to `find_in(text, pos)` →
    # `[start_idx, length]` or nil. Encapsulates the two axes —
    # regex vs substring × case-sensitive vs case-insensitive —
    # so the row scan stays loop-shaped regardless of mode.
    # Returns nil if `query` is an invalid regex while in regex mode.
    def build_search_matcher(query)
      if @search_regex_mode
        flags = @search_case_insensitive ? Regexp::IGNORECASE : 0
        re = Regexp.new(query, flags) rescue nil
        return nil unless re
        ->(text, pos) {
          m = re.match(text, pos)
          m && [m.begin(0), m.end(0) - m.begin(0)]
        }
      elsif @search_case_insensitive
        needle = query.downcase
        len = needle.length
        ->(text, pos) {
          idx = text.downcase.index(needle, pos)
          idx && [idx, len]
        }
      else
        len = query.length
        ->(text, pos) {
          idx = text.index(query, pos)
          idx && [idx, len]
        }
      end
    end

    def scan_row_for_matches(row, abs_row, matcher)
      text = row.map(&:char).join
      pos = 0
      while pos <= text.length && (hit = matcher.call(text, pos))
        idx, len = hit
        # Ruby's `Regexp#match(s, pos)` past `s.length` still
        # returns the trailing zero-width match, so any
        # zero-width regex (`\b`, `(?=…)`, `^`, `$`) would
        # spin forever without these two guards: bail if the
        # match doesn't start at or after `pos`, and forcibly
        # advance by 1 cell when the match is zero-width.
        break if idx < pos
        step = [len, 1].max
        @search_matches << [abs_row, idx, step]
        pos = idx + step
      end
    end

    def search_next
      return if @search_matches.empty?
      @search_index = (@search_index + 1) % @search_matches.size
      scroll_to_match
    end

    def search_prev
      return if @search_matches.empty?
      @search_index = (@search_index - 1) % @search_matches.size
      scroll_to_match
    end

    def scroll_to_match
      abs_row, = @search_matches[@search_index]
      tab = current_tab
      scrollback_size = tab.screen.scrollback.size
      if abs_row < scrollback_size
        tab.scroll_offset = scrollback_size - abs_row - (@rows / 2)
        tab.scroll_offset = tab.scroll_offset.clamp(0, scrollback_size)
      else
        tab.scroll_offset = 0
      end
    end

    # Called for every cell on every frame while searching; a linear
    # scan of all matches (tens of thousands for a one-letter query
    # over scrollback) per cell froze the UI. Index the matches by
    # row once per match list.
    def search_match_at?(abs_row, col)
      unless @search_rows_for.equal?(@search_matches)
        @search_rows_for = @search_matches
        @search_rows = @search_matches.group_by(&:first)
      end
      hits = @search_rows[abs_row]
      hits ? hits.any? { |_r, c, len| col >= c && col < c + len } : false
    end

    # The screen dropped `-delta` lines off the top of scrollback (or
    # grew it by delta): everything stored as an absolute row moves.
    def shift_absolute_rows(delta)
      @selection_anchor = shifted_row_pos(@selection_anchor, delta)
      @selection_end    = shifted_row_pos(@selection_end, delta)
      if @selection_word_anchor
        @selection_word_anchor = [[@selection_word_anchor[0] + delta, 0].max, *@selection_word_anchor[1..]]
      end
      unless @search_matches.empty?
        @search_matches.each { |m| m[0] += delta }
        @search_matches.reject! { |m| m[0] < 0 }
        @search_index = [@search_index, @search_matches.size - 1].min if @search_index
        @search_rows_for = nil   # rebuild the per-row index
      end
    end

    def shifted_row_pos(pos, delta)
      return nil unless pos
      [[pos[0] + delta, 0].max, pos[1]]
    end

    def current_search_match_at?(abs_row, col)
      return false if @search_index < 0 || @search_index >= @search_matches.size
      r, c, len = @search_matches[@search_index]
      r == abs_row && col >= c && col < c + len
    end

    URL_REGEX = /https?:\/\/\S+/

    def hyperlink_at(tab, abs_row, col)
      row = row_at(tab, abs_row)
      return nil unless row

      # Check OSC 8 hyperlink first
      cell = row[col]
      return cell.hyperlink if cell&.hyperlink

      # Detect URL in row text
      text = row.map(&:char).join
      text.scan(URL_REGEX) do |url|
        start = Regexp.last_match.begin(0)
        url = self.class.trim_url(url)
        if col >= start && col < start + url.length
          return url
        end
      end
      nil
    end

    # `\S+` swallows the punctuation that follows a URL in prose:
    # "see https://x.y/z." or "(https://x.y/z)". Drop trailing
    # sentence punctuation and quotes, and a closing bracket that
    # has no opening one inside the URL (Wikipedia-style links keep
    # theirs).
    def self.trim_url(url)
      url = url.sub(/[.,;:!?'"]+\z/, '')
      loop do
        last = url[-1]
        open = { ')' => '(', ']' => '[', '}' => '{' }[last]
        break unless open && url.count(open) < url.count(last)
        url = url[0...-1].sub(/[.,;:!?'"]+\z/, '')
      end
      url
    end

    # Schemes a Cmd+click may hand to NSWorkspace. An OSC 8 link's
    # text can say one thing while its target is `file:///…/x.app`,
    # `smb://`, `ssh://` or a custom app scheme, and NSWorkspace would
    # launch whatever handles it; only web and mail links go through.
    OPENABLE_URL_SCHEMES = %w[http https mailto].freeze

    def self.openable_url?(url)
      scheme = URI.parse(url.to_s).scheme
      scheme && OPENABLE_URL_SCHEMES.include?(scheme.downcase)
    rescue URI::InvalidURIError
      false
    end

    def open_url(url)
      unless self.class.openable_url?(url)
        warn "echoes: refusing to open #{url.inspect} (scheme not in #{OPENABLE_URL_SCHEMES.join('/')})"
        return
      end
      ns_url = ObjC::MSG_PTR_1.call(ObjC.cls('NSURL'), ObjC.sel('URLWithString:'), ObjC.nsstring(url))
      return if ns_url.null?
      workspace = ObjC::MSG_PTR.call(ObjC.cls('NSWorkspace'), ObjC.sel('sharedWorkspace'))
      ObjC::MSG_PTR_1.call(workspace, ObjC.sel('openURL:'), ns_url)
    end

    def row_at(tab, abs_row)
      scrollback = tab.screen.scrollback
      if abs_row < scrollback.size
        scrollback[abs_row]
      elsif abs_row - scrollback.size < tab.screen.rows
        tab.screen.grid[abs_row - scrollback.size]
      end
    end

    def word_boundaries_in_row(row, col)
      return nil if col < 0 || col >= row.size

      cls = char_class_of(row[col].char)
      start_col = col
      start_col -= 1 while start_col > 0 && char_class_of(row[start_col - 1].char) == cls
      end_col = col
      end_col += 1 while end_col < row.size - 1 && char_class_of(row[end_col + 1].char) == cls
      [start_col, end_col]
    end

    def char_class_of(c)
      if c.nil? || c.empty? || c == ' ' then :space
      elsif Echoes.config.word_separators.include?(c) then :separator
      else :word
      end
    end

    def selected_text_from_buffer(sr, sc, er, ec)
      screen = current_tab.screen
      scrollback = screen.scrollback
      out = +''
      (sr..er).each do |abs_row|
        row = if abs_row < scrollback.size
                scrollback[abs_row]
              else
                screen.grid[abs_row - scrollback.size]
              end
        next unless row

        from = (abs_row == sr) ? sc : 0
        to = (abs_row == er) ? ec : screen.cols - 1
        # Skip cells that are placeholders for a multi-cell character —
        # the second half of a wide CJK/emoji glyph (width == 0) and
        # OSC 66 continuation cells (multicell == :cont). Their `char`
        # is a leftover space from the cell reset; including it
        # produces "T e x t" instead of "Text" for scaled output.
        chars = row[from..to].reject { |c| c.width == 0 || c.multicell == :cont }.map(&:char)
        # A row that soft-wrapped onto the next is one logical line:
        # a long URL or command pastes back in one piece instead of
        # broken where the window happened to be.
        if abs_row < er && screen.row_wrapped?(abs_row)
          out << chars.join
        else
          out << chars.join.rstrip
          out << "\n" if abs_row < er
        end
      end
      out
    end

    def cell_selected?(row, col)
      range = selection_range
      return false unless range

      sr, sc, er, ec = range
      return false if row < sr || row > er
      return col >= sc && col <= ec if sr == er
      return col >= sc if row == sr
      return col <= ec if row == er

      true
    end

    # NSView's frame.size.height in points. Querying live (rather than caching
    # @view_height) avoids a class of bugs where the cached value got out of
    # sync after macOS state restoration resized the window asynchronously.
    def view_frame_height
      buf = Fiddle::Pointer.malloc(32, Fiddle::RUBY_FREE)
      sig = ObjC::MSG_PTR_1.call(ObjC.cls('NSView'), ObjC.sel('instanceMethodSignatureForSelector:'), ObjC.sel('frame'))
      inv = ObjC::MSG_PTR_1.call(ObjC.cls('NSInvocation'), ObjC.sel('invocationWithMethodSignature:'), sig)
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('setSelector:'), ObjC.sel('frame'))
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('invokeWithTarget:'), @view)
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('getReturnValue:'), buf)
      buf[0, 32].unpack('d4')[3]
    end

    # Extract NSPoint (x, y) from [event locationInWindow] via NSInvocation
    # to work around Fiddle only capturing d0 (not d1) on arm64
    def event_location(event_ptr)
      event_class = ObjC::MSG_PTR.call(event_ptr, ObjC.sel('class'))
      sig = ObjC::MSG_PTR_1.call(
        event_class, ObjC.sel('instanceMethodSignatureForSelector:'),
        ObjC.sel('locationInWindow')
      )
      inv = ObjC::MSG_PTR_1.call(
        ObjC.cls('NSInvocation'), ObjC.sel('invocationWithMethodSignature:'), sig
      )
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('setSelector:'), ObjC.sel('locationInWindow'))
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('invokeWithTarget:'), event_ptr)
      buf = Fiddle::Pointer.malloc(16, Fiddle::RUBY_FREE)
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('getReturnValue:'), buf)
      buf[0, 16].unpack('dd')
    end

    def create_bold_nsfont(font)
      fm = ObjC::MSG_PTR.call(ObjC.cls('NSFontManager'), ObjC.sel('sharedFontManager'))
      ObjC::MSG_PTR_1L.call(fm, ObjC.sel('convertFont:toHaveTrait:'), font, 0x2)  # NSBoldFontMask
    end

    def create_italic_nsfont(font)
      # NSFontManager's convertFont:toHaveTrait: returns an
      # autoreleased font whose pointer can shift call-to-call.
      # Without this cache the same italic cell churns through a
      # new pointer every frame, which busts y_offset_for_font's
      # (pointer-keyed) cache, breaks the run-merging signature,
      # and re-asks defaultLineHeightForFont — which on some
      # fonts returns a subtly different float each time and
      # makes italics jitter vertically in neovim et al.
      @italic_font_cache ||= {}
      cached = @italic_font_cache[font.to_i]
      return cached if cached
      fm = ObjC::MSG_PTR.call(ObjC.cls('NSFontManager'), ObjC.sel('sharedFontManager'))
      italic = ObjC::MSG_PTR_1L.call(fm, ObjC.sel('convertFont:toHaveTrait:'), font, 0x1)  # NSItalicFontMask
      @italic_font_cache[font.to_i] = ObjC.retain(italic)
    end

    # Used by Screen#put_multicell when an OSC 66 cell carries a
    # proportional font family (`f=`) without an explicit `w=`.
    # Returns the AppKit-measured pixel width of `text` in `family`
    # at the effective rendered size — Screen rounds up to whole
    # cells from there. `bold` measures the bold variant, which the
    # renderer swaps in for a bold cell.
    def measure_glyph(text, family, scale, frac_n, frac_d, bold = false)
      effective_scale = scale.to_f
      if frac_d > 0 && frac_n > 0
        effective_scale *= frac_n.to_f / frac_d.to_f
      end
      font = ObjC.retain(create_nsfont(@font_size * effective_scale, family: family))
      if bold
        regular = font
        font = ObjC.retain(create_bold_nsfont(regular))
        ObjC.release(regular)
      end
      attrs = ObjC.nsdict(ObjC::NSFontAttributeName => font)

      # Decompose: whitespace gets counted as ONE TERMINAL CELL per char
      # (multiplied by effective scale), non-whitespace gets measured by
      # the font.
      #
      # Why: every font's space-advance differs from @cell_width — even
      # "monospace" fonts often have space < M (PlemolJP35 Console NF is
      # the smoking gun here), and proportional fonts (Helvetica) have a
      # very narrow space. The family-measured branch in put_multicell
      # divides measured_px by @cell_pixel_width to pick mc_cols; if the
      # font's space measures narrower than one cell, a 12-cell trailing
      # pad collapses into 3 cells and the bg block of any line with
      # padding renders shorter than the longest line — non-rectangular
      # code blocks. Treating whitespace as exactly one cell respects the
      # cell-grid layout the renderer is targeting while letting visible
      # glyphs keep their proportional / kerned widths.
      ws_count = text.scan(/[ \t]/).size
      non_ws   = text.gsub(/[ \t]/, '')

      non_ws_w = if non_ws.empty?
                   0.0
                 else
                   ns = ObjC.nsstring(non_ws)
                   ObjC::MSG_RET_D_1.call(ns, ObjC.sel('sizeWithAttributes:'), attrs)
                 end

      width = non_ws_w + ws_count * @cell_width * effective_scale

      ObjC.release(font)
      width
    end

    # Single point that wires every host-callback a Screen needs
    # (clipboard, palette, glyph measurement, cell metrics, OSC 7772
    # capture). Called everywhere a new Screen comes into existence —
    # initial setup, create_tab, split_horizontal/vertical, and the
    # post-config update path.
    def wire_screen_handlers(pane)
      screen = pane.screen
      screen.clipboard_handler = method(:handle_clipboard)
      screen.glyph_measurer    = method(:measure_glyph)
      screen.cell_pixel_width  = @cell_width  if @cell_width
      screen.cell_pixel_height = @cell_height if @cell_height
      # Now that the Screen knows its real cell metrics, re-send
      # winsize so the pty's TIOCGWINSZ pixel fields carry the
      # measured dims — kitten icat and similar tools read those
      # via ioctl before falling back to CSI 14 t.
      pane.refresh_pty_pixel_size
      # Capture closure remembers which pane the OSC arrived for so
      # the renderer grabs the right sub-rect (split layouts have
      # several panes per view).
      screen.capture_handler   = ->(path) { capture_pane_to_png(pane, path) }
      # Once scrollback is full, every new line drops the oldest and
      # shifts the absolute row numbers the selection and search hits
      # are stored in; without this the highlight crept up a line per
      # line of output and Copy grabbed different text.
      screen.scrollback_shift_handler = ->(delta) {
        shift_absolute_rows(delta) if pane == current_tab&.active_pane
      }
      screen.notification_handler = ->(title, message) { post_notification(pane, title, message) }
      screen.display_info_handler = -> { display_info_json(pane) }
      screen.open_window_handler  = ->(args) { open_window_from_osc(pane, args) }
      # Release the retained NSBitmapImageRep when an animated
      # placement leaves @placements (Kitty a=d, erase-in-display,
      # scroll-off). Static placements have no rep — the closure
      # short-circuits on the :animated flag.
      screen.placement_disposer = ->(pl) {
        img = pl[:image]
        next unless img
        # One placement fewer holds the image; an animated image's
        # rep is released only when neither the kitty cache nor any
        # other placement still refers to it (it used to go with the
        # first placement to leave, leaving other placements of the
        # same GIF with a dangling frame).
        img[:refs] = [img[:refs].to_i - 1, 0].max
        KittyGraphics.release_image_if_unreferenced(img)
      }
      # OSC 7772 hide-pointer / show-pointer — same hide-or-show effect as
      # the user's Cmd+Shift+P toggle, but invokable from a child program
      # (e.g. a presentation tool that wants the cursor gone for the
      # duration of a talk). Guarded by @pointer_hidden so they stay
      # idempotent and don't unbalance NSCursor's ref-counted hide/unhide.
      screen.hide_pointer_handler = -> {
        next if @pointer_hidden
        ObjC::MSG_VOID.call(ObjC.cls('NSCursor'), ObjC.sel('hide'))
        @pointer_hidden = true
      }
      screen.show_pointer_handler = -> {
        next unless @pointer_hidden
        ObjC::MSG_VOID.call(ObjC.cls('NSCursor'), ObjC.sel('unhide'))
        @pointer_hidden = false
      }
    end

    # Post a macOS notification for an in-pane OSC 9 / OSC 777
    # request. Uses `osascript -e 'display notification …'` — the
    # one notification path that works without a properly-bundled
    # native launcher.
    #
    # macOS gates notifications by the calling app's bundle. UN
    # (UNUserNotificationCenter, the modern API) requires
    # `bundleProxyForCurrentProcess` to resolve, which only happens
    # when the process's `_NSGetExecutablePath` points inside a
    # `.app` bundle. Echoes' launcher is a bash script that `exec`s
    # into `ruby`, so the running process's main bundle is the
    # ruby install — UN throws on startup. NSUserNotification has
    # the same problem and is silently dropped on macOS 14+.
    #
    # osascript runs the AppleScript primitive `display notification`
    # which posts through the Script Editor host bundle. **If banners
    # don't appear, open System Settings → Notifications → Script
    # Editor and enable "Banners" or "Alerts"** — the notification
    # is being filed in Notification Center either way, but macOS's
    # display gating is per-host-bundle and Script Editor defaults
    # to "no banner alert". A proper fix is to ship Echoes with a
    # compiled native launcher so the .app's bundle context is
    # preserved across the exec into ruby; tracked as a follow-up.
    # Post a macOS notification for an in-pane OSC 9 / OSC 777
    # request. Prefers `terminal-notifier` when it's on $PATH —
    # it ships as its own .app with its own bundle ID, so the
    # notification registers under "terminal-notifier" in System
    # Settings → Notifications, where the user can toggle banner
    # permission and have it stick.
    #
    # Falls back to `osascript display notification` if
    # terminal-notifier isn't installed. The osascript path goes
    # through Script Editor's notification slot; whether a banner
    # actually shows depends on Script Editor's "Alert style"
    # setting in System Settings → Notifications (which is "None"
    # by default).
    #
    # The real fix for Echoes-attributed notifications needs a
    # compiled native launcher in Contents/MacOS/ so
    # NSBundle.mainBundle survives the exec into ruby; until then
    # `brew install terminal-notifier` is the recommended setup.
    # At most this many notifications per window of seconds; each one
    # spawns an osascript / terminal-notifier process, so a loop
    # printing `\e]9;x\a` must not fork thousands of them.
    NOTIFICATION_BURST = 5
    NOTIFICATION_WINDOW_S = 10.0

    # Mutates `times` (recent send timestamps) and says whether one
    # more may go out now.
    def self.notification_allowed?(times, now)
      times.reject! { |t| now - t > NOTIFICATION_WINDOW_S }
      return false if times.size >= NOTIFICATION_BURST
      times << now
      true
    end

    def post_notification(pane, title, message)
      @notification_times ||= []
      unless self.class.notification_allowed?(@notification_times, Process.clock_gettime(Process::CLOCK_MONOTONIC))
        warn "echoes notification: rate limit, dropping #{message.to_s[0, 40].inspect}"
        return
      end
      effective_title = (title && !title.empty? && title) || pane&.title || 'Echoes'
      if (tn = terminal_notifier_path)
        pid = Process.spawn(tn, '-title', effective_title.to_s, '-message', message.to_s,
                            in: '/dev/null', out: '/dev/null', err: '/dev/null')
      else
        script = "display notification #{applescript_quote(message)} " \
                 "with title #{applescript_quote(effective_title)}"
        pid = Process.spawn('osascript', '-e', script,
                            in: '/dev/null', out: '/dev/null', err: '/dev/null')
      end
      Process.detach(pid)
    rescue StandardError => e
      warn "echoes notification: #{e.class}: #{e.message}"
    end

    # Memoize the discovered path so we don't `which` on every call.
    def terminal_notifier_path
      return @terminal_notifier_path if defined?(@terminal_notifier_path)
      candidates = %w[
        /opt/homebrew/bin/terminal-notifier
        /usr/local/bin/terminal-notifier
      ]
      path = candidates.find { |p| File.executable?(p) }
      path ||= begin
        which = `command -v terminal-notifier 2>/dev/null`.strip
        which.empty? ? nil : which
      end
      @terminal_notifier_path = path
    end

    # AppleScript string literal: double-quoted, with `\` and `"`
    # escaped. Newlines pass through as `\n` which AppleScript
    # interprets as the literal two characters, which is fine for
    # the "build done" use case.
    def applescript_quote(str)
      escaped = str.to_s.gsub('\\', '\\\\\\\\').gsub('"', '\\"')
      %("#{escaped}")
    end

    # OSC 7772 ;capture handler. Writes the given pane's pixel buffer
    # to `path`, dispatching format from the file extension:
    #   .png  → rasterized PNG via NSBitmapImageRep (matches the
    #           view's backing scale; 2× pixel dims on Retina).
    #   else  → vector PDF via [NSView dataWithPDFInsideRect:]
    #           (default; typical terminal screenshots are 5-20×
    #           smaller than the PNG equivalent because text and
    #           rects survive as drawing ops, not raster pixels).
    # No reply on the wire — the caller polls the filesystem.
    NS_BITMAP_IMAGE_FILE_TYPE_PNG = 4

    # Pick raster vs vector by file extension. PDF is the default
    # for anything other than `.png` — it's both the cheaper and
    # more useful format for terminal content.
    def self.capture_format_for(path)
      File.extname(path).downcase == '.png' ? :png : :pdf
    end

    # OSC 7772 ;display-info handler. Returns a JSON string of
    # one entry per NSScreen with pixel dimensions and two flags:
    # `primary` (the screen that owns the menu bar) and `current`
    # (the screen the requesting Echoes window is on). The caller
    # uses `current` to pick "anywhere but here" for a second-screen
    # presentation window. Empty `[]` on any AppKit failure.
    def display_info_json(pane)
      screens = ObjC::MSG_PTR.call(ObjC.cls('NSScreen'), ObjC.sel('screens'))
      return '[]' if screens.nil? || screens.null?
      count = ObjC::MSG_RET_L.call(screens, ObjC.sel('count'))

      main_screen = ObjC::MSG_PTR.call(ObjC.cls('NSScreen'), ObjC.sel('mainScreen'))
      win_screen = nsscreen_for_pane(pane)

      entries = []
      count.times do |i|
        s = ObjC::MSG_PTR_L.call(screens, ObjC.sel('objectAtIndex:'), i)
        _, _, w, h = nsrect_via_invocation(s, 'frame')
        entries << {
          'index'   => i,
          'w'       => w.to_i,
          'h'       => h.to_i,
          'primary' => s.to_i == main_screen.to_i,
          'current' => win_screen && s.to_i == win_screen.to_i,
        }
      end
      JSON.generate(entries)
    rescue StandardError => e
      warn "echoes display-info: #{e.class}: #{e.message}"
      '[]'
    end

    # Return the NSScreen of the NSWindow that owns `pane`, or nil
    # if the pane isn't currently parented to any window state.
    def nsscreen_for_pane(pane)
      ws = @window_states.find { |w| w[:tabs]&.any? { |t| t.panes.include?(pane) } }
      return nil unless ws && ws[:nswindow]
      ObjC::MSG_PTR.call(ws[:nswindow], ObjC.sel('screen'))
    end

    # Invoke a zero-arg method on `target` that returns an NSRect
    # (4 doubles). Fiddle can't model "return 4 doubles" directly,
    # so we route through NSInvocation — same pattern as
    # event_location does for NSPoint.
    def nsrect_via_invocation(target, sel_name)
      target_class = ObjC::MSG_PTR.call(target, ObjC.sel('class'))
      sig = ObjC::MSG_PTR_1.call(
        target_class, ObjC.sel('instanceMethodSignatureForSelector:'),
        ObjC.sel(sel_name)
      )
      inv = ObjC::MSG_PTR_1.call(
        ObjC.cls('NSInvocation'), ObjC.sel('invocationWithMethodSignature:'), sig
      )
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('setSelector:'), ObjC.sel(sel_name))
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('invokeWithTarget:'), target)
      buf = Fiddle::Pointer.malloc(32, Fiddle::RUBY_FREE)
      ObjC::MSG_VOID_1.call(inv, ObjC.sel('getReturnValue:'), buf)
      buf[0, 32].unpack('dddd')  # x, y, w, h
    end

    # Standard macOS / Homebrew search dirs we want a child to be
    # able to find even when Echoes.app was launched by Finder
    # (which strips PATH down to /usr/bin:/bin:/usr/sbin:/sbin).
    DEFAULT_PATH_DIRS = %w[
      /opt/homebrew/bin
      /usr/local/bin
      /usr/bin
      /bin
      /usr/sbin
      /sbin
    ].freeze

    # Build the env Hash for a child program spawned via OSC 7772
    # ;open-window. Starts from Echoes' own NSProcessInfo-equivalent
    # env (Ruby's ENV) so PATH / HOME / USER / LANG / TERM / any
    # ECHOES_* vars naturally propagate, then patches in defaults
    # for the basics — Echoes.app launched by launchd from Finder
    # inherits a minimal env, so a child that came in via a
    # presentation tool can otherwise wind up without a usable
    # PATH or LANG.
    def child_env_for_open_window
      env = ENV.to_h
      env['PATH']  = merge_path(env['PATH'])
      env['HOME']  = ENV['HOME'] || Dir.home
      env['USER']  ||= (ENV['LOGNAME'] || `id -un 2>/dev/null`.chomp)
      env['LANG']  ||= 'en_US.UTF-8'
      env['TERM']  ||= Echoes.config.term
      # See pane.rb: don't propagate rbenv's version pin into a
      # snapshot a child would otherwise inherit, or the child's
      # `.ruby-version` lookup short-circuits.
      env.delete('RBENV_VERSION')
      env.delete('RBENV_DIR')
      env
    end

    # Union the parent's PATH with DEFAULT_PATH_DIRS, preserving
    # parent order so the parent's preferences win, and dedup so we
    # don't double up entries the parent already has. Adding rather
    # than replacing means a user who already exported a tuned PATH
    # from their shell config keeps it intact.
    def merge_path(parent_path)
      seen = {}
      out  = []
      (parent_path.to_s.split(':') + DEFAULT_PATH_DIRS).each do |dir|
        next if dir.empty? || seen[dir]
        seen[dir] = true
        out << dir
      end
      out.join(':')
    end

    # OSC 7772 ;open-window handler. Parses
    # `display=N:program=<base64-argv>:fullscreen=yes|no`, decodes
    # the base64 JSON-encoded argv, and opens a new window on
    # NSScreen.screens[N] running that argv via PTY. fullscreen=yes
    # uses the screen's full frame with a borderless, above-menu-bar
    # window; otherwise visibleFrame with the default style mask.
    # Fire-and-forget: no reply. The caller polls for whatever
    # signal the launched program emits (e.g. a unix socket).
    def open_window_from_osc(pane, args_str)
      params = {}
      args_str.to_s.split(':').each do |pair|
        k, v = pair.split('=', 2)
        next if k.nil? || k.empty? || v.nil?
        params[k] = v
      end

      display_index = (params['display'] || '0').to_i
      fullscreen    = params['fullscreen'] == 'yes'
      program_b64   = params['program']
      return unless program_b64

      json_str = program_b64.delete("\r\n\t ").unpack1('m0')
      argv = JSON.parse(json_str)
      return unless argv.is_a?(Array) && !argv.empty? && argv.all?(String)

      # The request arrived in the pane's output stream, so anything
      # that can print there (a cat'ed file, a remote host) could have
      # sent it. Only pre-approved programs run without asking.
      case self.class.open_window_policy(argv, Echoes.config)
      when :allow
      when :ask
        return unless confirm_open_window(argv)
      else
        warn "echoes open-window: refused #{argv.first} (not in allowed_programs)"
        return
      end

      open_external_window(argv: argv, display_index: display_index, fullscreen: fullscreen)
    rescue StandardError => e
      warn "echoes open-window: #{e.class}: #{e.message}"
    end

    # :allow when argv[0] matches an allowed_programs entry by absolute
    # path or basename, otherwise the configured fallback (:ask/:deny).
    def self.open_window_policy(argv, config)
      program = argv.first.to_s
      allowed = config.allowed_programs.any? do |entry|
        entry.start_with?('/') ? entry == program : entry == File.basename(program)
      end
      allowed ? :allow : config.open_window_requests
    end

    # Cmd-W on an editor pane with unwritten changes threw them away
    # without a word, and a tab with ssh or a build still running
    # closed just as quietly. Ask, naming the files or the process.
    def confirm_discard_unsaved?(panes)
      dirty = panes.select(&:unsaved_changes?)
      unless dirty.empty?
        names = dirty.map { |p| p.editor.file ? File.basename(p.editor.file) : '[No Name]' }
        return false unless confirm_dialog("Discard unsaved changes to #{names.join(', ')}?",
                                           "The editor buffer has changes that haven't been written. Closing discards them.",
                                           'Discard')
      end
      if Echoes.config.confirm_close_running
        busy = panes.select(&:busy?)
        unless busy.empty?
          names = busy.filter_map(&:foreground_process_name).uniq
          what = names.empty? ? 'A process is' : "#{names.join(', ')} #{names.size == 1 ? 'is' : 'are'}"
          return false unless confirm_dialog("#{what} still running. Close anyway?",
                                             "Closing sends the process a hangup signal. Set confirm_close_running false in echoes.conf to skip this dialog.",
                                             'Close')
        end
      end
      true
    end

    # windowShouldClose: (the red button). The windowWillClose:
    # observer does the bookkeeping once this has said yes.
    public def window_should_close(view_ptr)
      ws = @view_to_ws[view_ptr.to_i]
      return true unless ws
      confirm_discard_unsaved?(ws[:tabs].to_a.flat_map(&:panes))
    end

    # applicationShouldTerminate: (Cmd+Q) across every window.
    public def application_should_terminate?
      save_window_state
      confirm_discard_unsaved?(@window_states.flat_map { |ws| ws[:tabs].to_a.flat_map(&:panes) })
    end

    def confirm_open_window(argv)
      confirm_dialog("A program in this terminal wants to open a new window running:",
                     "#{argv.join(' ')}\n\nAdd it to allowed_programs in echoes.conf to skip this dialog.",
                     'Open Window')
    end

    # Modal yes/no NSAlert; true when the first (affirmative) button
    # was pressed. The 60 Hz timer runs in the default run-loop mode,
    # so it stays quiet while the modal loop runs.
    def confirm_dialog(message, informative, ok_label)
      alert = ObjC::MSG_PTR.call(ObjC::MSG_PTR.call(ObjC.cls('NSAlert'), ObjC.sel('alloc')), ObjC.sel('init'))
      ObjC::MSG_VOID_1.call(alert, ObjC.sel('setMessageText:'), ObjC.nsstring(message))
      ObjC::MSG_VOID_1.call(alert, ObjC.sel('setInformativeText:'), ObjC.nsstring(informative))
      ObjC::MSG_PTR_1.call(alert, ObjC.sel('addButtonWithTitle:'), ObjC.nsstring(ok_label))
      ObjC::MSG_PTR_1.call(alert, ObjC.sel('addButtonWithTitle:'), ObjC.nsstring('Cancel'))
      ObjC::MSG_RET_L.call(alert, ObjC.sel('runModal')) == 1000  # NSAlertFirstButtonReturn
    ensure
      ObjC.release(alert) if alert && !alert.null?
    end

    # Open a new window running `argv` (e.g. ["/usr/local/bin/przn",
    # "--audience", …]) on a specific display. Sizes the content
    # area to the screen's frame (fullscreen) or visibleFrame, picks
    # cell rows/cols that fit, and routes lifecycle through the
    # standard tab/pane/window-state pipeline so the window
    # auto-closes when the child program exits.
    def open_external_window(argv:, display_index:, fullscreen:)
      screens = ObjC::MSG_PTR.call(ObjC.cls('NSScreen'), ObjC.sel('screens'))
      count = ObjC::MSG_RET_L.call(screens, ObjC.sel('count'))
      return if display_index < 0 || display_index >= count
      target = ObjC::MSG_PTR_L.call(screens, ObjC.sel('objectAtIndex:'), display_index)

      rect_sel = fullscreen ? 'frame' : 'visibleFrame'
      sx, sy, sw, sh = nsrect_via_invocation(target, rect_sel)

      cols = (sw / @cell_width).floor
      rows = (sh / @cell_height).floor
      cols = [cols, 20].max
      rows = [rows, 5].max

      tab = Tab.new(command: argv, rows: rows, cols: cols, embedded: false,
                    env: child_env_for_open_window)
      tab.title = File.basename(argv.first.to_s)
      tab.panes.each { |pn| wire_screen_handlers(pn) }

      style_mask = fullscreen ? 0 : ObjC::NSWindowStyleMaskDefault
      level      = fullscreen ? 25 : nil  # NSStatusWindowLevel
      build_window_around_tabs(tabs: [tab], active: 0,
        frame: [sx, sy, sw, sh], style_mask: style_mask,
        title: tab.title, level: level)
    end

    # Tear-out: build a new window around an EXISTING tab (already
    # has live PTY / panes) and place it so its top-left lands near
    # the cursor drop point.
    def open_window_with_tab(tab, at_screen_point:)
      # Inherit the source window's content size so the moved tab
      # doesn't get re-laid-out at a different size mid-PTY-session.
      _, _, sw, sh = nsrect_via_invocation(@window, 'frame')

      # Screen / visibleFrame for clamping. Position the new window so
      # its TOP-LEFT lands at the drop point — AppKit window origin
      # is bottom-left in screen coords, so subtract height for y.
      drop_x, drop_y = at_screen_point
      origin_x = drop_x
      origin_y = drop_y - sh
      src_screen = ObjC::MSG_PTR.call(@window, ObjC.sel('screen'))
      if src_screen && !src_screen.null?
        vfx, vfy, vfw, vfh = nsrect_via_invocation(src_screen, 'visibleFrame')
        origin_x = origin_x.clamp(vfx, vfx + vfw - [sw, vfw].min)
        origin_y = origin_y.clamp(vfy, vfy + vfh - [sh, vfh].min)
      end

      build_window_around_tabs(tabs: [tab], active: 0,
        frame: [origin_x, origin_y, sw, sh],
        style_mask: ObjC::NSWindowStyleMaskDefault,
        title: tab.title)
    end

    # Shared NSWindow / NSView / state-registration scaffolding for
    # every code path that births a new Echoes window — programmatic
    # open (open_external_window) and tab tear-out (open_window_with_tab).
    # Caller passes already-built Tab(s); we don't construct or rewire
    # them, so this works for both fresh-spawned PTYs and live tabs
    # moved over from another window.
    def build_window_around_tabs(tabs:, active:, frame:, style_mask:,
                                  title: nil, level: nil)
      save_window_state
      # Fresh per-window font retains (see open_new_window for the why).
      create_fonts

      sx, sy, sw, sh = frame
      new_window = ObjC::MSG_PTR.call(ObjC.cls('NSWindow'), ObjC.sel('alloc'))
      new_window = ObjC::MSG_PTR_RECT_L_L_I.call(
        new_window, ObjC.sel('initWithContentRect:styleMask:backing:defer:'),
        sx, sy, sw, sh, style_mask, ObjC::NSBackingStoreBuffered, 0
      )
      ObjC::MSG_VOID_1.call(new_window, ObjC.sel('setTitle:'),
                             ObjC.nsstring(title || Echoes.config.window_title))
      ObjC::MSG_VOID_L.call(new_window, ObjC.sel('setCollectionBehavior:'), 1 << 7)
      ObjC::MSG_VOID_I.call(new_window, ObjC.sel('setAcceptsMouseMovedEvents:'), 1)
      ObjC::MSG_VOID_L.call(new_window, ObjC.sel('setLevel:'), level) if level

      new_view = ObjC::MSG_PTR.call(@view_class, ObjC.sel('alloc'))
      new_view = ObjC::MSG_PTR_RECT.call(new_view, ObjC.sel('initWithFrame:'),
                                          0.0, 0.0, sw, sh)
      register_drag_types(new_view)

      ObjC::MSG_VOID_1.call(new_window, ObjC.sel('setContentView:'), new_view)
      ObjC::MSG_VOID_1.call(new_window, ObjC.sel('makeKeyAndOrderFront:'), @app)
      ObjC::MSG_VOID_1.call(new_window, ObjC.sel('makeFirstResponder:'), new_view)
      ObjC::MSG_VOID_I.call(@app, ObjC.sel('activateIgnoringOtherApps:'), 1)

      nc = ObjC::MSG_PTR.call(ObjC.cls('NSNotificationCenter'), ObjC.sel('defaultCenter'))
      ObjC::MSG_VOID_4.call(nc, ObjC.sel('addObserver:selector:name:object:'),
        new_view, ObjC.sel('windowDidBecomeKey:'),
        ObjC.nsstring('NSWindowDidBecomeKeyNotification'), new_window)
      ObjC::MSG_VOID_4.call(nc, ObjC.sel('addObserver:selector:name:object:'),
        new_view, ObjC.sel('windowDidResignKey:'),
        ObjC.nsstring('NSWindowDidResignKeyNotification'), new_window)
      ObjC::MSG_VOID_4.call(nc, ObjC.sel('addObserver:selector:name:object:'),
        new_view, ObjC.sel('windowWillClose:'),
        ObjC.nsstring('NSWindowWillCloseNotification'), new_window)
      # The red close button would otherwise release the NSWindow
      # while @window_states still points at it, and the next timer
      # tick would message the freed object. Keep it alive; the
      # windowWillClose: observer does the bookkeeping.
      ObjC::MSG_VOID_I.call(new_window, ObjC.sel('setReleasedWhenClosed:'), 0)
      ObjC::MSG_VOID_1.call(new_window, ObjC.sel('setDelegate:'), new_view)

      @window = new_window
      @view = new_view
      @tabs = tabs
      @active_tab = active
      @search_mode = false
      @search_query = +""
      @search_matches = []
      @search_index = -1
      @search_regex_mode = false
      @search_case_insensitive = false
      @bell_flash = 0
      @marked_text = nil
      @current_event = nil
      @selection_anchor = nil
      @selection_end = nil
      @selection_word_anchor = nil
      @drag_start_tab_index = nil
      @drag_start_point = nil
      @drag_insertion_index = nil
      @last_cursor_row = nil
      @auto_scroll_direction = nil
      @auto_scroll_col = nil
      @window_focused = true

      ws = {}
      @window_states << ws
      @view_to_ws[@view.to_i] = ws
      save_window_state
    end

    # Register both the file-URL drag type (existing paste-on-drop
    # behavior) and our private tab-drag type on a fresh view, so the
    # window can be both a Finder drop target and a tab drop target.
    def register_drag_types(view)
      arr = ObjC::MSG_PTR.call(ObjC.cls('NSMutableArray'), ObjC.sel('array'))
      ObjC::MSG_VOID_1.call(arr, ObjC.sel('addObject:'), ObjC::NSPasteboardTypeFileURL)
      ObjC::MSG_VOID_1.call(arr, ObjC.sel('addObject:'),
                             ObjC.nsstring(ObjC::EchoesPasteboardTypeTab))
      ObjC::MSG_VOID_1.call(view, ObjC.sel('registerForDraggedTypes:'), arr)
    end

    # Where an OSC 7772 ;capture request may write. The requested path
    # (relative names land in capture_directory) must resolve inside
    # capture_directory with no symlink in the way, must not already
    # exist, and must end in .png or .pdf. Returns nil to refuse. The
    # request comes from the pane's output stream, so this is what
    # stops `\e]7772;capture;~/.zshrc\a` from clobbering a file.
    def self.capture_target_path(requested, config = Echoes.config)
      dir = config.capture_directory
      return nil if dir.nil? || requested.to_s.empty?
      return nil unless %w[.png .pdf].include?(File.extname(requested).downcase)
      FileUtils.mkdir_p(dir)
      base = File.realpath(dir)
      full = File.expand_path(requested, base)
      return nil if File.exist?(full) || File.symlink?(full)
      parent = File.realpath(File.dirname(full))
      return nil unless parent == base || parent.start_with?(base + '/')
      File.join(parent, File.basename(full))
    rescue SystemCallError
      nil
    end

    def capture_pane_to_png(pane, requested_path)
      return unless @view
      tab = current_tab
      return unless tab
      path = self.class.capture_target_path(requested_path)
      unless path
        warn "echoes capture: refused #{requested_path.inspect} (must be a new .png/.pdf under capture_directory)"
        return
      end
      rect_info = tab.pane_tree.layout(0, 0, @cols, @rows).find { |r| r[:pane] == pane }
      return unless rect_info

      gy = grid_y_offset
      px = rect_info[:x] * @cell_width
      py = gy + rect_info[:y] * @cell_height
      pw = rect_info[:w] * @cell_width
      ph = rect_info[:h] * @cell_height

      bytes =
        case self.class.capture_format_for(path)
        when :png then png_bytes_for_view_rect(px, py, pw, ph)
        else           pdf_bytes_for_view_rect(px, py, pw, ph)
        end
      return unless bytes
      File.binwrite(path, bytes)
    rescue => e
      warn "echoes capture: #{e.class}: #{e.message}"
    end

    def pdf_bytes_for_view_rect(px, py, pw, ph)
      data = ObjC::MSG_PTR_RECT.call(
        @view, ObjC.sel('dataWithPDFInsideRect:'),
        px, py, pw, ph
      )
      return nil if data.nil? || data.null?
      length    = ObjC::MSG_RET_L.call(data, ObjC.sel('length'))
      bytes_ptr = ObjC::MSG_PTR.call(data, ObjC.sel('bytes'))
      bytes_ptr.to_str(length)
    end

    def png_bytes_for_view_rect(px, py, pw, ph)
      rep = ObjC::MSG_PTR_RECT.call(
        @view, ObjC.sel('bitmapImageRepForCachingDisplayInRect:'),
        px, py, pw, ph
      )
      return nil if rep.nil? || rep.null?
      ObjC::MSG_VOID_RECT_1.call(
        @view, ObjC.sel('cacheDisplayInRect:toBitmapImageRep:'),
        px, py, pw, ph, rep
      )
      empty_dict = ObjC.nsdict({})
      data = ObjC::MSG_PTR_L_1.call(
        rep, ObjC.sel('representationUsingType:properties:'),
        NS_BITMAP_IMAGE_FILE_TYPE_PNG, empty_dict
      )
      return nil if data.nil? || data.null?
      length    = ObjC::MSG_RET_L.call(data, ObjC.sel('length'))
      bytes_ptr = ObjC::MSG_PTR.call(data, ObjC.sel('bytes'))
      bytes_ptr.to_str(length)
    end

    def create_nsfont(size, family: nil)
      family ||= Echoes.config.font_family
      if family
        font = ObjC::MSG_PTR_1D.call(
          ObjC.cls('NSFont'), ObjC.sel('fontWithName:size:'),
          ObjC.nsstring(family), size
        )
        # NSFont returns nil if the family isn't installed; fall back
        # to the monospaced system font so a bad OSC 66 `f=` doesn't
        # leave the cell unrendered.
        return font if font && font.to_i != 0
      end
      ObjC::MSG_PTR_2D.call(
        ObjC.cls('NSFont'), ObjC.sel('monospacedSystemFontOfSize:weight:'),
        size, 0.0
      )
    end

    def update_cell_metrics
      if Echoes.config.font_family
        attrs = ObjC.nsdict({ObjC::NSFontAttributeName => @font})
        ns_m = ObjC.nsstring("M")
        @cell_width = ObjC::MSG_RET_D_1.call(ns_m, ObjC.sel('sizeWithAttributes:'), attrs)
      else
        @cell_width = ObjC::MSG_RET_D.call(@font, ObjC.sel('maximumAdvancement'))
      end
      ascender = ObjC::MSG_RET_D.call(@font, ObjC.sel('ascender'))
      descender = ObjC::MSG_RET_D.call(@font, ObjC.sel('descender'))
      leading = ObjC::MSG_RET_D.call(@font, ObjC.sel('leading'))
      @cell_height = ascender - descender + leading
      @font_default_line_height = ObjC::MSG_RET_D.call(@font, ObjC.sel('defaultLineHeightForFont'))
      @font_default_ascender = ascender
      @font_default_family = ObjC.to_ruby_string(ObjC::MSG_PTR.call(@font, ObjC.sel('familyName')))
      @tab_font_line_height = @tab_font ?
        ObjC::MSG_RET_D.call(@tab_font, ObjC.sel('defaultLineHeightForFont')) :
        @font_default_line_height
      @font_y_offset_cache = {}

      # Propagate cell metrics to all pane screens (sixel sizing,
      # OSC 66 proportional-glyph layout). Handler refs are
      # idempotent so re-wiring on every font change is fine.
      @window_states.each do |ws|
        ws[:tabs]&.each do |tab|
          tab.panes.each { |pane| wire_screen_handlers(pane) }
        end
      end
    end

    # SGR 4:n styles → NSUnderlineStyle. 4:3 (curly) has no AppKit
    # equivalent and draws as a thick line so it still stands out
    # from a plain underline, as neovim's undercurl diagnostics expect.
    def self.underline_style_mask(style)
      case style
      when 2 then ObjC::NSUnderlineStyleDouble
      when 3 then ObjC::NSUnderlineStyleThick
      when 4 then ObjC::NSUnderlineStyleSingle | ObjC::NSUnderlinePatternDot
      when 5 then ObjC::NSUnderlineStyleSingle | ObjC::NSUnderlinePatternDash
      else ObjC::NSUnderlineStyleSingle
      end
    end

    def font_for_char(char)
      return @font if char.ascii_only?

      cached = @font_cache[char]
      return cached if cached

      ns_str = ObjC.nsstring(char)
      ns_len = ObjC::MSG_RET_L.call(ns_str, ObjC.sel('length'))
      fallback = ObjC::CTFontCreateForString.call(@font, ns_str, 0, ns_len)
      if fallback.to_i == @font.to_i
        @font_cache[char] = @font
      else
        @font_cache[char] = ObjC.retain(fallback)
      end
      @font_cache[char]
    end

    # Aligns a non-@font run's baseline with the @font baseline.
    # AppKit's drawAtPoint pins the line box top to (x, y), but
    # the formula it uses to derive the baseline from y differs
    # between same-family variants and unrelated families:
    #
    #   - Same-family bold/italic siblings: AppKit lays out using
    #     `defaultLineHeightForFont`, and a wider bold LH pushes
    #     the bold baseline downward (e.g. PlemolJP35 Console NF:
    #     regular LH=24, bold LH=29). Shifting by LH-delta puts
    #     them back on the same row.
    #   - Unrelated fallbacks (CJK, emoji, symbol fonts pulled in
    #     by CTFontCreateForString): LH-delta tracks total line
    #     box height but not where the *glyph* sits inside it. A
    #     geometric-symbol font with a smaller ascender ends up
    #     rendering ▶ visibly too high alongside ASCII text. The
    #     ascender delta is the better metric here.
    #
    # So pick the metric based on whether the font shares
    # @font's family.
    def y_offset_for_font(font)
      return 0.0 if font.to_i == @font.to_i
      cached = @font_y_offset_cache[font.to_i]
      return cached if cached
      font_family = ObjC.to_ruby_string(ObjC::MSG_PTR.call(font, ObjC.sel('familyName')))
      offset =
        if font_family == @font_default_family
          font_lh = ObjC::MSG_RET_D.call(font, ObjC.sel('defaultLineHeightForFont'))
          @font_default_line_height - font_lh
        else
          font_ascender = ObjC::MSG_RET_D.call(font, ObjC.sel('ascender'))
          @font_default_ascender - font_ascender
        end
      @font_y_offset_cache[font.to_i] = offset
    end

    MODIFIED_KEYS = {
      "\u{F700}" => ['1', 'A'],   # Up
      "\u{F701}" => ['1', 'B'],   # Down
      "\u{F702}" => ['1', 'D'],   # Left
      "\u{F703}" => ['1', 'C'],   # Right
      "\u{F728}" => ['3', '~'],   # Delete
      "\u{F729}" => ['1', 'H'],   # Home
      "\u{F72B}" => ['1', 'F'],   # End
      "\u{F72C}" => ['5', '~'],   # Page Up
      "\u{F72D}" => ['6', '~'],   # Page Down
      "\u{F704}" => ['1', 'P'],   # F1
      "\u{F705}" => ['1', 'Q'],   # F2
      "\u{F706}" => ['1', 'R'],   # F3
      "\u{F707}" => ['1', 'S'],   # F4
      "\u{F708}" => ['15', '~'],  # F5
      "\u{F709}" => ['17', '~'],  # F6
      "\u{F70A}" => ['18', '~'],  # F7
      "\u{F70B}" => ['19', '~'],  # F8
      "\u{F70C}" => ['20', '~'],  # F9
      "\u{F70D}" => ['21', '~'],  # F10
      "\u{F70E}" => ['23', '~'],  # F11
      "\u{F70F}" => ['24', '~'],  # F12
    }.freeze

    # What xterm sends for Ctrl plus a key. Letters mask to their
    # control byte; the digits and punctuation that have a C0 meaning
    # get it explicitly, since `('3'.ord & 0x1F)` is ^S (XOFF, which
    # froze output) where xterm sends ESC. Ctrl+Option prefixes ESC.
    CONTROL_KEY_BYTES = {
      '2' => "\x00", ' ' => "\x00", '@' => "\x00",
      '3' => "\e",   '[' => "\e",
      '4' => "\x1c", '\\' => "\x1c",
      '5' => "\x1d", ']' => "\x1d",
      '6' => "\x1e", '^' => "\x1e",
      '7' => "\x1f", '_' => "\x1f", '-' => "\x1f", '/' => "\x1f",
      '8' => "\x7f", '?' => "\x7f",
      "\x7f" => "\x08",   # Ctrl+Backspace
    }.freeze

    # NSEvent's device-dependent bits tell the two Option keys apart.
    NX_DEVICELALTKEYMASK = 0x20
    NX_DEVICERALTKEYMASK = 0x40

    def self.option_is_alt?(flags, setting)
      case setting
      when :both  then true
      when :none  then false
      when :left  then (flags & NX_DEVICELALTKEYMASK) != 0
      when :right then (flags & NX_DEVICERALTKEYMASK) != 0
      else true
      end
    end

    # The rest of NSEvent's device-dependent modifier bits, used to
    # tell which of a pair of modifier keys changed in flagsChanged:.
    NX_DEVICELCTLKEYMASK   = 0x0001
    NX_DEVICELSHIFTKEYMASK = 0x0002
    NX_DEVICERSHIFTKEYMASK = 0x0004
    NX_DEVICELCMDKEYMASK   = 0x0008
    NX_DEVICERCMDKEYMASK   = 0x0010
    NX_DEVICERCTLKEYMASK   = 0x2000

    # kitty keyboard protocol modifier bits for an NSEvent's flags.
    # Option is Alt only when configured to act as it; otherwise it is
    # composing a character and is no modifier at all to the program.
    def self.kitty_modifiers(flags, option_as_alt)
      mods = 0
      mods |= KittyKeyboard::SHIFT if (flags & ObjC::NSEventModifierFlagShift) != 0
      mods |= KittyKeyboard::CTRL if (flags & ObjC::NSEventModifierFlagControl) != 0
      mods |= KittyKeyboard::SUPER if (flags & ObjC::NSEventModifierFlagCommand) != 0
      mods |= KittyKeyboard::CAPS_LOCK if (flags & ObjC::NSEventModifierFlagCapsLock) != 0
      if (flags & ObjC::NSEventModifierFlagOption) != 0 && option_is_alt?(flags, option_as_alt)
        mods |= KittyKeyboard::ALT
      end
      mods
    end

    # NSEvent's function-key placeholders (U+F700..) and the C0 bytes
    # that stand for keys, named as the protocol's functional keys.
    FUNCTIONAL_KEY_CHARS = {
      "\u{F700}" => :up, "\u{F701}" => :down, "\u{F702}" => :left, "\u{F703}" => :right,
      **(1..35).to_h { |n| [[0xF704 + n - 1].pack('U'), :"f#{n}"] },
      "\u{F727}" => :insert, "\u{F728}" => :delete, "\u{F729}" => :home, "\u{F72B}" => :end,
      "\u{F72C}" => :page_up, "\u{F72D}" => :page_down,
      "\u{F72E}" => :print_screen, "\u{F72F}" => :scroll_lock, "\u{F730}" => :pause, "\u{F735}" => :menu,
      "\e" => :escape, "\r" => :enter, "\t" => :tab, "\x19" => :tab, "\x7f" => :backspace,
      "\x03" => :kp_enter,
    }.freeze

    KEYPAD_KEY_CHARS = {
      **(0..9).to_h { |n| [n.to_s, :"kp_#{n}"] },
      '.' => :kp_decimal, '/' => :kp_divide, '*' => :kp_multiply, '-' => :kp_subtract,
      '+' => :kp_add, '=' => :kp_equal, ',' => :kp_separator,
    }.freeze
    KEYPAD_TEXT_KEYS = KEYPAD_KEY_CHARS.values.freeze

    def self.functional_key_for(chars, numpad)
      return nil if chars.nil? || chars.empty?
      (numpad && KEYPAD_KEY_CHARS[chars]) || FUNCTIONAL_KEY_CHARS[chars]
    end

    # keyCode of a flagsChanged: event => [protocol key, bit that is set
    # while that key is down]. Caps Lock has no down state: it toggles.
    MODIFIER_KEY_CODES = {
      56 => [:left_shift, NX_DEVICELSHIFTKEYMASK], 60 => [:right_shift, NX_DEVICERSHIFTKEYMASK],
      59 => [:left_control, NX_DEVICELCTLKEYMASK], 62 => [:right_control, NX_DEVICERCTLKEYMASK],
      58 => [:left_alt, NX_DEVICELALTKEYMASK],     61 => [:right_alt, NX_DEVICERALTKEYMASK],
      55 => [:left_super, NX_DEVICELCMDKEYMASK],   54 => [:right_super, NX_DEVICERCMDKEYMASK],
      57 => [:caps_lock, nil],
    }.freeze

    def self.modifier_key_change(key_code, flags)
      name, mask = MODIFIER_KEY_CODES[key_code]
      return nil unless name
      [name, (mask.nil? || (flags & mask) != 0) ? :press : :release]
    end

    def self.control_sequence(chars, flags)
      return nil if chars.nil? || chars.empty?
      key = chars[0]
      byte = CONTROL_KEY_BYTES[key]
      byte ||= (key.ord & 0x1F).chr if key.match?(/[A-Za-z]/)
      return nil unless byte
      (flags & ObjC::NSEventModifierFlagOption) != 0 ? "\e#{byte}" : byte
    end

    def modifier_param(flags)
      m = 1
      m += 1 if (flags & ObjC::NSEventModifierFlagShift) != 0
      m += 2 if (flags & ObjC::NSEventModifierFlagOption) != 0
      m += 4 if (flags & ObjC::NSEventModifierFlagControl) != 0
      m
    end

    def map_modified_key(chars, mod)
      entry = MODIFIED_KEYS[chars]
      return nil unless entry

      param, final = entry
      "\e[#{param};#{mod}#{final}"
    end

    KEYPAD_APP_MAP = {
      '0' => "\eOp", '1' => "\eOq", '2' => "\eOr", '3' => "\eOs",
      '4' => "\eOt", '5' => "\eOu", '6' => "\eOv", '7' => "\eOw",
      '8' => "\eOx", '9' => "\eOy", '-' => "\eOm", '+' => "\eOk",
      '*' => "\eOj", '/' => "\eOo", '.' => "\eOn", "\r" => "\eOM",
      '=' => "\eOX",
    }.freeze

    def map_special_keys(chars, app_cursor = false, app_keypad: false)
      if app_keypad && (seq = KEYPAD_APP_MAP[chars])
        return seq
      end

      case chars
      when "\u{F700}" then app_cursor ? "\eOA" : "\e[A"    # Up
      when "\u{F701}" then app_cursor ? "\eOB" : "\e[B"    # Down
      when "\u{F702}" then app_cursor ? "\eOD" : "\e[D"    # Left
      when "\u{F703}" then app_cursor ? "\eOC" : "\e[C"    # Right
      when "\u{F728}" then "\e[3~"   # Delete
      when "\u{F729}" then "\e[H"    # Home
      when "\u{F72B}" then "\e[F"    # End
      when "\u{F72C}" then "\e[5~"   # Page Up
      when "\u{F72D}" then "\e[6~"   # Page Down
      when "\u{F704}" then "\eOP"    # F1
      when "\u{F705}" then "\eOQ"    # F2
      when "\u{F706}" then "\eOR"    # F3
      when "\u{F707}" then "\eOS"    # F4
      when "\u{F708}" then "\e[15~"  # F5
      when "\u{F709}" then "\e[17~"  # F6
      when "\u{F70A}" then "\e[18~"  # F7
      when "\u{F70B}" then "\e[19~"  # F8
      when "\u{F70C}" then "\e[20~"  # F9
      when "\u{F70D}" then "\e[21~"  # F10
      when "\u{F70E}" then "\e[23~"  # F11
      when "\u{F70F}" then "\e[24~"  # F12
      else chars
      end
    end

    def build_color_table
      ansi_rgb = [
        [0.0,  0.0,  0.0],   # 0: black
        [0.8,  0.0,  0.0],   # 1: red
        [0.0,  0.8,  0.0],   # 2: green
        [0.8,  0.8,  0.0],   # 3: yellow
        [0.0,  0.0,  0.8],   # 4: blue
        [0.8,  0.0,  0.8],   # 5: magenta
        [0.0,  0.8,  0.8],   # 6: cyan
        [0.75, 0.75, 0.75],  # 7: white
        [0.5,  0.5,  0.5],   # 8: bright black
        [1.0,  0.0,  0.0],   # 9: bright red
        [0.0,  1.0,  0.0],   # 10: bright green
        [1.0,  1.0,  0.0],   # 11: bright yellow
        [0.0,  0.0,  1.0],   # 12: bright blue
        [1.0,  0.0,  1.0],   # 13: bright magenta
        [0.0,  1.0,  1.0],   # 14: bright cyan
        [1.0,  1.0,  1.0],   # 15: bright white
      ]

      # Override with active-profile palette (falls through to the
      # legacy top-level Echoes.config.color_palette when the user's
      # config doesn't declare any profiles).
      if (palette = @active_profile&.color_palette)
        palette.each_with_index do |rgb, i|
          ansi_rgb[i] = rgb if i < 16 && rgb
        end
      end

      colors = {}
      ansi_rgb.each_with_index do |(r, g, b), i|
        colors[i] = make_color(r, g, b)
      end

      # 6x6x6 color cube (indices 16-231)
      216.times do |i|
        r_val, g_val, b_val = self.class.xterm_cube_rgb(i)
        colors[16 + i] = make_color(r_val / 255.0, g_val / 255.0, b_val / 255.0)
      end

      # Grayscale ramp (indices 232-255)
      24.times do |i|
        idx = 232 + i
        v = (8 + 10 * i) / 255.0
        colors[idx] = make_color(v, v, v)
      end

      colors
    end

    # xterm adds the held modifiers to the button code: 4 Shift,
    # 8 Meta (Option here), 16 Control. vim and tmux distinguish
    # Ctrl+click and Shift+click by these bits.
    def mouse_modifier_bits(event_ptr)
      flags = ObjC::MSG_RET_L.call(event_ptr, ObjC.sel('modifierFlags'))
      bits = 0
      bits |= 4  if (flags & ObjC::NSEventModifierFlagShift) != 0
      bits |= 8  if (flags & ObjC::NSEventModifierFlagOption) != 0
      bits |= 16 if (flags & ObjC::NSEventModifierFlagControl) != 0
      bits
    end

    def send_mouse_event(tab, button, col, row, release: false)
      cx = col + 1
      cy = row + 1
      if tab.screen.mouse_encoding == :sgr
        final = release ? 'm' : 'M'
        tab.write_input("\e[<#{button};#{cx};#{cy}#{final}")
      else
        tab.write_input("\e[M#{(button + 32).chr}#{(cx + 32).chr}#{(cy + 32).chr}")
      end
    rescue Errno::EIO, IOError
    end

    # The 6x6x6 cube (indices 16-231) uses xterm's levels, which every
    # theme and 256-colour app assumes; evenly spaced 0,51,102,… made
    # the cube noticeably darker than other terminals.
    XTERM_CUBE_LEVELS = [0, 95, 135, 175, 215, 255].freeze

    def self.xterm_cube_rgb(i)
      [XTERM_CUBE_LEVELS[i / 36], XTERM_CUBE_LEVELS[(i / 6) % 6], XTERM_CUBE_LEVELS[i % 6]]
    end

    def resolve_color(val, default)
      case val
      when nil then default
      when Integer then @colors[val]
      when Array
        key = (val[0] << 16) | (val[1] << 8) | val[2]
        @rgb_color_cache[key] ||= begin
          # Each entry is a retained NSColor. A chafa/timg image or a
          # lolcat gradient can touch tens of thousands of distinct
          # colours; past the cap, release the lot and start over.
          if @rgb_color_cache.size >= RGB_COLOR_CACHE_LIMIT
            @rgb_color_cache.each_value { |c| ObjC.release(c) }
            @rgb_color_cache.clear
            release_faint_colors
          end
          make_color(val[0] / 255.0, val[1] / 255.0, val[2] / 255.0)
        end
      else default
      end
    end

    RGB_COLOR_CACHE_LIMIT = 4096

    # colorWithAlphaComponent: returns a fresh autoreleased object, so
    # faint text got a new colour per cell, which changed the run
    # signature cell by cell: faint text drew one glyph at a time and
    # lost its ligatures. Cache per base colour; the cache is dropped
    # with the truecolour cache whose pointers key it.
    def faint_color_for(color)
      @faint_color_cache ||= {}
      @faint_color_cache[color.to_i] ||= ObjC.retain(make_color_with_alpha(color, 0.5))
    end

    def release_faint_colors
      @faint_color_cache&.each_value { |c| ObjC.release(c) }
      @faint_color_cache = {}
    end

    def make_color_with_alpha(color, alpha)
      ObjC::MSG_PTR_D.call(color, ObjC.sel('colorWithAlphaComponent:'), alpha)
    end

    def cached_nsstring(str)
      @nsstring_cache[str] ||= ObjC.retain(ObjC.nsstring(str))
    end

    def nsstring_from_input(obj_ptr)
      is_attr = ObjC::MSG_PTR_1.call(obj_ptr, ObjC.sel('isKindOfClass:'), ObjC.cls('NSAttributedString'))
      if is_attr.to_i != 0
        ns_str = ObjC::MSG_PTR.call(obj_ptr, ObjC.sel('string'))
        ObjC.to_ruby_string(ns_str)
      else
        ObjC.to_ruby_string(obj_ptr)
      end
    end

    def make_color(r, g, b, a = 1.0)
      ObjC.retain(ObjC::MSG_PTR_4D.call(
        ObjC.cls('NSColor'), ObjC.sel('colorWithRed:green:blue:alpha:'),
        r, g, b, a
      ))
    end

    # Paint the pane's background (set via OSC 7772). `spec` is the
    # hash the parser stored on `screen.background`:
    #   {type: :flat,   colors: [[r,g,b,a]]}
    #   {type: :linear, angle: Float, colors: [[r,g,b,a], ...]}
    # Cell-level bg colors paint on top, so selection / highlight /
    # themed cells still occlude correctly. Unknown types (e.g.
    # :radial — not implemented) are a no-op.
    def draw_pane_background(spec, px, py, pane_cols, pane_rows)
      colors = spec[:colors]
      return if !colors || colors.empty?
      w = pane_cols * @cell_width
      h = pane_rows * @cell_height

      case spec[:type]
      when :flat
        rgba  = colors.first
        color = make_color(*rgba)
        ObjC::MSG_VOID.call(color, ObjC.sel('setFill'))
        ObjC::NSRectFill.call(px, py, w, h)
        ObjC.release(color)
      when :linear
        return if colors.size < 2
        # First cut supports two endpoint colors. If the spec carries
        # more, treat first/last as the endpoints — N-color NSArray
        # construction through Fiddle is awkward and isn't required
        # for the keynote-style two-color use case that motivated
        # this.
        start_rgba = colors.first
        end_rgba   = colors.last
        ns_start = make_color(*start_rgba)
        ns_end   = make_color(*end_rgba)
        alloc = ObjC::MSG_PTR.call(ObjC.cls('NSGradient'), ObjC.sel('alloc'))
        gradient = ObjC::MSG_PTR_2.call(alloc, ObjC.sel('initWithStartingColor:endingColor:'),
                                        ns_start, ns_end)

        ObjC::MSG_VOID_RECT_D.call(gradient, ObjC.sel('drawInRect:angle:'),
                                   px, py, w, h, spec[:angle].to_f)

        ObjC.release(gradient)
        ObjC.release(ns_start)
        ObjC.release(ns_end)
      end
    end

    # Paint each `bg-fill` overlay rectangle on top of the base pane
    # background but below cell content. `fills` is a list of
    # {rect: [r1,c1,r2,c2], color: [r,g,b,a]} hashes accumulated by
    # the OSC 7772 `bg-fill` parser. Coordinates are 0-indexed and
    # inclusive on both ends; the rect is clipped to the pane bounds
    # so out-of-range emitter values don't draw outside the pane.
    def draw_pane_fills(fills, px, py, pane_cols, pane_rows)
      fills.each do |fill|
        rect  = fill[:rect]
        rgba  = fill[:color]
        next unless rect && rgba && rect.size == 4
        r1, c1, r2, c2 = rect
        r1 = r1.clamp(0, pane_rows - 1)
        r2 = r2.clamp(0, pane_rows - 1)
        c1 = c1.clamp(0, pane_cols - 1)
        c2 = c2.clamp(0, pane_cols - 1)
        next if r1 > r2 || c1 > c2

        x = px + c1 * @cell_width
        y = py + r1 * @cell_height
        w = (c2 - c1 + 1) * @cell_width
        h = (r2 - r1 + 1) * @cell_height

        ns = make_color(*rgba)
        ObjC::MSG_VOID.call(ns, ObjC.sel('setFill'))
        ObjC::NSRectFill.call(x, y, w, h)
        ObjC.release(ns)
      end
    end
  end

  # Detect a "shake to find pointer" gesture from a stream of mouse
  # samples. Looks at the trailing WINDOW seconds of motion: a shake
  # is several quick direction reversals over a meaningful distance.
  # Tuned for casual wrist-shakes; not a substitute for the OS's own
  # accessibility feature, which kicks in for the visible system
  # cursor regardless of what apps are doing.
  class ShakeDetector
    WINDOW   = 0.5    # seconds of history to consider
    MIN_REVS = 3      # direction reversals required
    MIN_PATH = 150.0  # cumulative pixels of motion required

    def initialize
      @samples = []
    end

    # Add a (time, x, y) sample. Returns true on the call where a
    # shake first crosses the threshold; callers should treat this
    # as edge-triggered and follow up with #reset.
    def observe(t, x, y)
      @samples << [t, x, y]
      cutoff = t - WINDOW
      @samples.shift while @samples.first && @samples.first[0] < cutoff
      return false if @samples.size < 4
      detect
    end

    def reset
      @samples.clear
    end

    private

    def detect
      reversals = 0
      path = 0.0
      prev_dx = nil
      prev_dy = nil
      (1...@samples.size).each do |i|
        _, x0, y0 = @samples[i - 1]
        _, x1, y1 = @samples[i]
        dx = x1 - x0
        dy = y1 - y0
        next if dx.zero? && dy.zero?
        path += Math.sqrt(dx * dx + dy * dy)
        if prev_dx
          if (prev_dx * dx < 0) || (prev_dy * dy < 0)
            reversals += 1
          end
        end
        prev_dx = dx
        prev_dy = dy
      end
      reversals >= MIN_REVS && path >= MIN_PATH
    end
  end
end
