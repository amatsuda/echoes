# frozen_string_literal: true

module Echoes
  class Parser
    def initialize(screen, writer: nil)
      @screen = screen
      @writer = writer
      @state = :ground
      @params = []
      @current_param = +""
      @private_flag = false
      @csi_prefix = nil  # tracks <, =, > prefix bytes in CSI
      @csi_intermediate = nil
      @osc_string = +""
      @esc_intermediate = nil
      @dcs_params = []
      @dcs_current_param = +""
      @dcs_data = "".b
      @utf8_buf = "".b
      @utf8_remaining = 0
    end

    def feed(data)
      data.each_byte do |byte|
        process_byte(byte)
      end
    end

    private

    REPLACEMENT_CHAR = "\u{FFFD}"
    CSI_PARAM_LIMIT = 32
    CSI_PARAM_MAX_LEN = 64
    BG_FILLS_LIMIT = 256
    # 16 MB to accommodate OSC 1337 ;File= base64-encoded image
    # payloads (iTerm2 inline images). Non-image OSCs are short
    # and don't notice the higher cap.
    OSC_BUFFER_LIMIT = 16 * 1024 * 1024
    DCS_BUFFER_LIMIT = 1024 * 1024  # 1 MB (sixel images can be large)
    APC_BUFFER_LIMIT = 16 * 1024 * 1024  # 16 MB (kitty graphics can be big)

    def process_byte(byte)
      # UTF-8 continuation bytes
      if @utf8_remaining > 0
        if byte >= 0x80 && byte <= 0xBF
          @utf8_buf << byte.chr(Encoding::BINARY)
          @utf8_remaining -= 1
          if @utf8_remaining == 0
            char = @utf8_buf.force_encoding('UTF-8')
            if char.valid_encoding?
              @screen.put_char(char)
            else
              @screen.put_char(REPLACEMENT_CHAR)
            end
            @utf8_buf = "".b
          end
        else
          # Not a continuation byte — emit replacement for truncated sequence
          @screen.put_char(REPLACEMENT_CHAR)
          @utf8_remaining = 0
          @utf8_buf = "".b
          # Reprocess this byte
          process_byte(byte)
        end
        return
      end

      case @state
      when :ground
        ground(byte)
      when :escape
        escape(byte)
      when :escape_intermediate
        escape_intermediate(byte)
      when :csi_entry
        csi_entry(byte)
      when :csi_param
        csi_param(byte)
      when :osc_string
        osc_string(byte)
      when :apc_string
        apc_string(byte)
      when :dcs_entry
        dcs_entry(byte)
      when :dcs_param
        dcs_param(byte)
      when :dcs_passthrough
        dcs_passthrough(byte)
      when :dcs_ignore
        dcs_ignore(byte)
      end
    end

    def ground(byte)
      case byte
      when 0x1B # ESC
        @state = :escape
      when 0x0D # CR
        @screen.carriage_return
      when 0x0A, 0x0B, 0x0C # LF, VT, FF
        @screen.line_feed
      when 0x08 # BS
        @screen.backspace
      when 0x09 # HT
        @screen.tab
      when 0x0E # SO (shift out -> G1)
        @screen.active_charset = 1
      when 0x0F # SI (shift in -> G0)
        @screen.active_charset = 0
      when 0x07 # BEL
        @screen.bell = true
      when 0x00..0x1F
        # ignore other C0 controls
      when 0x20..0x7E # printable ASCII
        @screen.put_char(byte.chr)
      when 0x80..0xBF # unexpected continuation byte
        @screen.put_char(REPLACEMENT_CHAR)
      when 0xC2..0xDF # UTF-8 2-byte
        @utf8_buf = byte.chr(Encoding::BINARY)
        @utf8_remaining = 1
      when 0xE0..0xEF # UTF-8 3-byte
        @utf8_buf = byte.chr(Encoding::BINARY)
        @utf8_remaining = 2
      when 0xF0..0xF4 # UTF-8 4-byte (up to U+10FFFF)
        @utf8_buf = byte.chr(Encoding::BINARY)
        @utf8_remaining = 3
      when 0xC0, 0xC1, 0xF5..0xFF # invalid lead bytes
        @screen.put_char(REPLACEMENT_CHAR)
      end
    end

    def escape(byte)
      case byte
      when 0x5B # [
        @state = :csi_entry
        @params = []
        @current_param = +""
        @private_flag = false
        @csi_prefix = nil
        @csi_intermediate = nil
      when 0x50 # P (DCS)
        @state = :dcs_entry
        @dcs_params = []
        @dcs_current_param = +""
        @dcs_data = "".b
        @dcs_intermediate = nil
        @string_overflow = false
      when 0x5D # ]
        @state = :osc_string
        @osc_string = "".b
        @string_overflow = false
      when 0x5F # _ (APC — Application Program Command)
        @state = :apc_string
        @apc_string = "".b
        @string_overflow = false
      when 0x37 # 7
        @screen.save_cursor
        @state = :ground
      when 0x38 # 8
        @screen.restore_cursor
        @state = :ground
      when 0x63 # c
        @screen.reset
        @state = :ground
      when 0x44 # D
        @screen.line_feed
        @state = :ground
      when 0x45 # E (NEL - Next Line)
        @screen.carriage_return
        @screen.line_feed
        @state = :ground
      when 0x48 # H (HTS - Horizontal Tab Set)
        @screen.set_tab_stop
        @state = :ground
      when 0x4D # M
        @screen.reverse_index
        @state = :ground
      when 0x4E # N (SS2 — single shift G2)
        @screen.single_shift = 2
        @state = :ground
      when 0x4F # O (SS3 — single shift G3)
        @screen.single_shift = 3
        @state = :ground
      when 0x3D # = (application keypad mode)
        @screen.application_keypad = true
        @state = :ground
      when 0x3E # > (normal keypad mode)
        @screen.application_keypad = false
        @state = :ground
      when 0x20..0x2F # intermediate bytes
        @esc_intermediate = byte
        @state = :escape_intermediate
      else
        @state = :ground
      end
    end

    def escape_intermediate(byte)
      case byte
      when 0x20..0x2F
        @esc_intermediate = byte
      when 0x30..0x7E
        dispatch_escape_intermediate(byte)
        @state = :ground
      else
        @state = :ground
      end
    end

    def dispatch_escape_intermediate(final)
      case @esc_intermediate
      when 0x23 # #
        @screen.decaln if final == 0x38  # ESC # 8
      when 0x28 # ( => G0
        charset = final == 0x30 ? :dec_special : :ascii
        @screen.designate_charset(0, charset)
      when 0x29 # ) => G1
        charset = final == 0x30 ? :dec_special : :ascii
        @screen.designate_charset(1, charset)
      when 0x2A # * => G2
        charset = final == 0x30 ? :dec_special : :ascii
        @screen.designate_charset(2, charset)
      when 0x2B # + => G3
        charset = final == 0x30 ? :dec_special : :ascii
        @screen.designate_charset(3, charset)
      end
    end

    def csi_entry(byte)
      case byte
      when 0x3F # ?
        @private_flag = true
        @state = :csi_param
      when 0x3C..0x3E # <, =, > (private parameter prefixes)
        @csi_prefix = byte
        @state = :csi_param
      when 0x30..0x39 # 0-9
        @current_param << byte.chr
        @state = :csi_param
      when 0x3A # : (sub-parameter separator)
        @current_param << ':'
        @state = :csi_param
      when 0x3B # ;
        @params << @current_param if @params.size < CSI_PARAM_LIMIT
        @current_param = +""
        @state = :csi_param
      when 0x20..0x2F # intermediate bytes
        @csi_intermediate = byte.chr
        @state = :csi_param
      when 0x40..0x7E # final byte
        dispatch_csi(byte.chr)
        @state = :ground
      when 0x18, 0x1A # CAN, SUB — abort sequence
        @state = :ground
      else
        @state = :csi_param
      end
    end

    def csi_param(byte)
      case byte
      when 0x30..0x39 # 0-9
        # Long enough for any colon-joined SGR sub-parameter list;
        # further digits of a runaway number are dropped.
        @current_param << byte.chr if @current_param.size < CSI_PARAM_MAX_LEN
      when 0x3A # : (sub-parameter separator)
        @current_param << ':'
      when 0x3B # ;
        @params << @current_param if @params.size < CSI_PARAM_LIMIT
        @current_param = +""
      when 0x20..0x2F # intermediate bytes
        @csi_intermediate = byte.chr
      when 0x40..0x7E # final byte
        dispatch_csi(byte.chr)
        @state = :ground
      when 0x1B # ESC interrupts
        @state = :escape
      when 0x18, 0x1A # CAN, SUB — abort sequence
        @state = :ground
      when 0x0D # CR
        @screen.carriage_return
      when 0x0A, 0x0B, 0x0C # LF, VT, FF
        @screen.line_feed
      when 0x08 # BS
        @screen.backspace
      when 0x09 # HT
        @screen.tab
      when 0x07 # BEL
        @screen.bell = true
      end
    end

    def osc_string(byte)
      case byte
      when 0x07 # BEL terminates OSC
        dispatch_osc unless @string_overflow
        @state = :ground
      when 0x1B # ESC — dispatch OSC, enter escape state for ST (\)
        dispatch_osc unless @string_overflow
        @state = :escape
      else
        # Past the limit the rest of the string is still consumed up
        # to its terminator (and then dropped); falling back to ground
        # here printed the remainder of a huge payload as text.
        if @osc_string.bytesize < OSC_BUFFER_LIMIT
          @osc_string << byte
        else
          @string_overflow = true
        end
      end
    end

    # APC (Application Program Command) accumulator. Mirrors the
    # OSC state shape: bytes accumulate until BEL or ST (`ESC \`),
    # then `dispatch_apc` routes by namespace prefix. Currently
    # only the kitty graphics protocol (`G…`) lives in here.
    def apc_string(byte)
      case byte
      when 0x07 # BEL terminates APC
        dispatch_apc unless @string_overflow
        @state = :ground
      when 0x1B # ESC — dispatch, enter escape state for ST (\)
        dispatch_apc unless @string_overflow
        @state = :escape
      else
        if @apc_string.bytesize < APC_BUFFER_LIMIT
          @apc_string << byte
        else
          @string_overflow = true
        end
      end
    end

    def dcs_entry(byte)
      case byte
      when 0x30..0x39
        @dcs_current_param << byte.chr
        @state = :dcs_param
      when 0x3B
        @dcs_params << @dcs_current_param
        @dcs_current_param = +""
        @state = :dcs_param
      when 0x20..0x2F # intermediate bytes (+, etc.)
        @dcs_intermediate = byte
        @state = :dcs_param
      when 0x40..0x7E # final byte
        @dcs_params << @dcs_current_param unless @dcs_current_param.empty?
        @state = dcs_state_for_final(byte)
      when 0x1B
        @state = :escape
      end
    end

    # Only `q` (sixel) and `+q` (XTGETTCAP) are consumed; everything
    # else, including `$q` (DECRQSS, unanswered for now) and tmux's
    # `tmux;` passthrough, is swallowed up to ST instead of dropping
    # to ground, which used to print the body as text.
    def dcs_state_for_final(byte)
      if byte == 0x71 && (@dcs_intermediate.nil? || @dcs_intermediate == 0x2B)
        :dcs_passthrough
      else
        @dcs_ignore_esc = false
        :dcs_ignore
      end
    end

    # Swallow until ST (ESC \). An ESC followed by anything else stays
    # inside the string: tmux's passthrough doubles every ESC in its
    # payload, so `\e\e]0;hi\a` must not become an OSC of our own.
    def dcs_ignore(byte)
      if @dcs_ignore_esc
        @dcs_ignore_esc = false
        @state = :ground if byte == 0x5C
      elsif byte == 0x1B
        @dcs_ignore_esc = true
      end
    end

    def dcs_param(byte)
      case byte
      when 0x30..0x39
        @dcs_current_param << byte.chr
      when 0x3B
        @dcs_params << @dcs_current_param
        @dcs_current_param = +""
      when 0x20..0x2F # intermediate bytes
        @dcs_intermediate = byte
      when 0x40..0x7E # final byte
        @dcs_params << @dcs_current_param unless @dcs_current_param.empty?
        @state = dcs_state_for_final(byte)
      when 0x1B
        @state = :escape
      end
    end

    def dcs_passthrough(byte)
      if byte == 0x1B
        dispatch_dcs unless @string_overflow
        @state = :escape
      elsif @dcs_data.bytesize < DCS_BUFFER_LIMIT
        @dcs_data << byte
      else
        @string_overflow = true
      end
    end

    def dispatch_dcs
      if @dcs_intermediate == 0x2B # '+' => XTGETTCAP
        dispatch_xtgettcap(@dcs_data)
      else
        params = @dcs_params.map { |s| s.empty? ? 0 : s.to_i }
        @screen.put_sixel(@dcs_data, params)
      end
    end

    TCAP_RESPONSES = {
      'Co' => '256',                # max colors
      'RGB' => '1',                 # direct color support
      'Su' => '1',                  # styled underlines
      'Ms' => '\033]52;%p1%s;%p2%s\033\\\\',  # clipboard (OSC 52)
    }.freeze

    def dispatch_xtgettcap(data)
      return unless @writer

      # Data contains hex-encoded capability names separated by ';'
      names = data.force_encoding('ASCII').split(';')
      names.each do |hex_name|
        name = [hex_name].pack('H*') rescue next
        value = name == 'TN' ? Echoes.config.term : TCAP_RESPONSES[name]
        if value
          hex_value = value.unpack1('H*')
          hex_key = name.unpack1('H*')
          @writer.call("\eP1+r#{hex_key}=#{hex_value}\e\\")
        else
          hex_key = name.unpack1('H*')
          @writer.call("\eP0+r#{hex_key}\e\\")
        end
      end
    end

    # APC body shape:  G<comma-separated-options>;<base64-payload>
    # Anything not starting with `G` is some other private APC
    # subprotocol we don't handle; ignore silently.
    def dispatch_apc
      body = @apc_string
      return if body.empty?
      return unless body.getbyte(0) == 0x47  # 'G'
      meta_and_payload = body.byteslice(1..) || ''.b
      meta, payload = meta_and_payload.split(';'.b, 2)
      meta    = (meta || '').force_encoding('UTF-8')
      payload = (payload || ''.b)
      require_relative 'kitty_graphics'
      @kitty_state ||= {chunks: {}, cache: {}}
      KittyGraphics.handle_chunk(@kitty_state, meta, payload,
                                 screen: @screen, writer: @writer)
    end

    def dispatch_osc
      code, rest = @osc_string.split(';'.b, 2)
      return unless rest

      code.force_encoding('UTF-8')
      rest.force_encoding('UTF-8')

      case code
      when '0', '2'
        @screen.title = rest
        return
      when '8'
        _params, uri = rest.split(';', 2)
        @screen.set_hyperlink(uri && !uri.empty? ? uri : nil)
        return
      when '7'
        @screen.current_directory = rest
        return
      when '4'
        dispatch_osc4(rest)
        return
      when '10'
        dispatch_osc_default_color(:fg, 10, rest)
        return
      when '11'
        dispatch_osc_default_color(:bg, 11, rest)
        return
      when '12'
        dispatch_osc_default_color(:cursor, 12, rest)
        return
      when '52'
        dispatch_osc52(rest)
        return
      when '9'
        # OSC 9 (iTerm2): everything after `9;` is the message body.
        # Use the pane title as the notification title; the host
        # decides how to render it.
        deliver_notification(nil, rest)
        return
      when '777'
        dispatch_osc777(rest)
        return
      when '133'
        dispatch_osc133(rest)
        return
      when '7772'
        dispatch_osc7772(rest)
        return
      when '1337'
        require_relative 'iterm2_images'
        Iterm2Images.handle(rest, screen: @screen, writer: @writer)
        return
      when '66'
        # fall through to multicell handling below
      else
        return
      end
      meta_str, text = rest.split(';', 2)
      return unless text

      text.force_encoding('UTF-8')
      @screen.put_multicell(text, **parse_multicell_meta(meta_str, allow_extensions: false))
    end

    # Parse the `key=value:key=value:...` meta block that lives in
    # the second field of OSC 66 (and of OSC 7772 ;multicell).
    # `allow_extensions: false` accepts only the kitty spec keys
    # (s/w/n/d/v/h) so OSC 66 stays strictly compatible with other
    # terminals — Echoes-private knobs (f=family, flip=h|v|hv, grid=1) are
    # routed through OSC 7772 ;multicell, where collisions with a
    # future kitty spec extension can't surprise emitters.
    def parse_multicell_meta(meta_str, allow_extensions:)
      params = {scale: 1, width: 0, frac_n: 0, frac_d: 0, valign: 0, halign: 0,
                 family: nil, flip_h: false, flip_v: false, grid: false}
      meta_str.to_s.split(':').each do |pair|
        k, v = pair.split('=', 2)
        next unless v
        case k
        when 's' then params[:scale]  = v.to_i.clamp(1, 7)
        # `w=` was capped at 7 to follow the Kitty multicell spec, but
        # the explicit-width path is the only practical way to do
        # server-side slide-level centering (block spans the row, halign=2
        # centers text within it). Raise the cap so a 30-wide title block
        # at scale=5 (block_w = 150 cells) is representable; sane decks
        # don't approach this. The lower bound (non-negative) is kept.
        when 'w' then params[:width]  = [v.to_i, 0].max
        when 'n' then params[:frac_n] = v.to_i.clamp(0, 15)
        when 'd' then params[:frac_d] = v.to_i.clamp(0, 15)
        when 'v' then params[:valign] = v.to_i.clamp(0, 3)
        when 'h' then params[:halign] = v.to_i.clamp(0, 2)
        when 'f'
          # Family name. Names with ':' aren't representable here
          # because ':' is the meta-field separator — use ',' or
          # omit the colon (e.g. "Helvetica Neue", not "Foo:Italic").
          params[:family] = v if allow_extensions && !v.empty?
        when 'grid'
          # `grid=1` reserves `scale × source_chars` cells for a
          # run with a family instead of its measured width.
          params[:grid] = v == '1' if allow_extensions
        when 'flip'
          # Mirror the rendered glyph(s). `flip=h` horizontal,
          # `flip=v` vertical, `flip=hv` / `flip=vh` both. Handy
          # for direction-having emojis (e.g. flipping 🐇 to face
          # the other way).
          if allow_extensions
            flip = v.downcase
            params[:flip_h] = flip.include?('h')
            params[:flip_v] = flip.include?('v')
          end
        end
      end
      params
    end

    def dispatch_osc_default_color(key, osc_code, spec)
      if spec == '?'
        if @writer && @screen.palette_handler
          rgb = @screen.palette_handler.call(:get, key)
          if rgb
            r, g, b = rgb
            @writer.call("\e]#{osc_code};rgb:#{format('%04x', r)}/#{format('%04x', g)}/#{format('%04x', b)}\e\\")
          end
        end
      elsif spec =~ /\Argb:([0-9a-fA-F]+)\/([0-9a-fA-F]+)\/([0-9a-fA-F]+)\z/
        r = scale_color_component($1)
        g = scale_color_component($2)
        b = scale_color_component($3)
        @screen.palette_handler&.call(:set, key, [r, g, b])
      end
    end

    def dispatch_osc4(rest)
      # OSC 4 can contain multiple index;spec pairs
      parts = rest.split(';')
      parts.each_slice(2) do |index_str, spec|
        break unless spec
        idx = index_str.to_i
        next if idx < 0 || idx > 255

        if spec == '?'
          # Query: respond with current color
          if @writer && @screen.palette_handler
            rgb = @screen.palette_handler.call(:get, idx)
            if rgb
              r, g, b = rgb
              @writer.call("\e]4;#{idx};rgb:#{format('%04x', r)}/#{format('%04x', g)}/#{format('%04x', b)}\e\\")
            end
          end
        else
          # Set: parse color spec (rgb:RR/GG/BB or rgb:RRRR/GGGG/BBBB)
          if spec =~ /\Argb:([0-9a-fA-F]+)\/([0-9a-fA-F]+)\/([0-9a-fA-F]+)\z/
            r_s, g_s, b_s = $1, $2, $3
            r = scale_color_component(r_s)
            g = scale_color_component(g_s)
            b = scale_color_component(b_s)
            @screen.palette_handler&.call(:set, idx, [r, g, b])
          end
        end
      end
    end

    def scale_color_component(hex)
      val = hex.to_i(16)
      case hex.length
      when 1 then val * 0x1111
      when 2 then val * 0x0101
      when 3 then val * 0x0010 + (val >> 4)
      when 4 then val
      else val
      end
    end

    # OSC 133 — semantic prompt boundaries. The wider ecosystem
    # (FinalTerm, iTerm2, kitty, WezTerm, VS Code) reads these to enable
    # click-to-rerun, semantic copy, jump-by-prompt, and pipe-to-AI.
    # Echoes records them on the Screen so future UI features (and
    # tests, today) can navigate by command.
    # Echoes-private OSC namespace. Format:
    #   \e]7772;<command>;<args>\a
    # Other terminals ignore the unknown OSC code, so emitters degrade
    # gracefully. Supported commands:
    #   bg-color    ; #rrggbb              (solid pane background)
    #   bg-gradient ; type=linear:angle=N:colors=#rrggbb,#rrggbb[,...]
    #   bg-fill     ; color=#rrggbb:rect=row1,col1,row2,col2
    #   bg-clear                           (revert to default_bg)
    #   capture     ; <absolute-path-to.png>
    #   display-info                        (sync query — host writes
    #                                        \e]7772;display-info;<json>\a
    #                                        back to the pty)
    #   open-window ; display=N:program=<base64-argv>:fullscreen=yes|no
    #   multicell   ; <params> ; <text>    (OSC-66-shaped multicell + the
    #                                        Echoes-only knobs `f=family`
    #                                        and `flip=h|v|hv`. Use this
    #                                        instead of putting extensions
    #                                        on OSC 66 so portable emitters
    #                                        can keep OSC 66 strictly
    #                                        kitty-compatible.)
    def dispatch_osc7772(rest)
      command, args = rest.split(';', 2)
      case command
      when 'multicell'
        meta_str, text = (args || '').split(';', 2)
        return unless text
        text.force_encoding('UTF-8')
        @screen.put_multicell(text, **parse_multicell_meta(meta_str, allow_extensions: true))
      when 'bg-color'
        rgba = parse_hex_color((args || '').strip)
        if rgba
          @screen.background = {type: :flat, colors: [rgba]}
          @screen.mark_all_dirty if @screen.respond_to?(:mark_all_dirty)
        end
      when 'bg-gradient'
        spec = parse_bg_gradient_args(args || '')
        if spec
          @screen.background = spec
          @screen.mark_all_dirty if @screen.respond_to?(:mark_all_dirty)
        end
      when 'bg-fill'
        fill = parse_bg_fill_args(args || '')
        if fill && @screen.respond_to?(:bg_fills) && @screen.bg_fills
          # Every fill is drawn every frame; a program re-sending its
          # fills on each redraw without ;bg-clear would pile them up.
          @screen.bg_fills.shift while @screen.bg_fills.size >= BG_FILLS_LIMIT
          @screen.bg_fills << fill
          @screen.mark_all_dirty if @screen.respond_to?(:mark_all_dirty)
        end
      when 'bg-clear'
        @screen.background = nil
        @screen.bg_fills.clear if @screen.respond_to?(:bg_fills) && @screen.bg_fills
        @screen.mark_all_dirty if @screen.respond_to?(:mark_all_dirty)
      when 'capture'
        path = (args || '').strip
        if !path.empty? && @screen.respond_to?(:capture_handler) && @screen.capture_handler
          @screen.capture_handler.call(path)
        end
      when 'display-info'
        if @screen.respond_to?(:display_info_handler) && @screen.display_info_handler
          json = @screen.display_info_handler.call.to_s
          @writer.call("\e]7772;display-info;#{json}\a") if @writer
        end
      when 'open-window'
        if @screen.respond_to?(:open_window_handler) && @screen.open_window_handler
          @screen.open_window_handler.call(args || '')
        end
      when 'hide-pointer'
        if @screen.respond_to?(:hide_pointer_handler) && @screen.hide_pointer_handler
          @screen.hide_pointer_handler.call
        end
      when 'show-pointer'
        if @screen.respond_to?(:show_pointer_handler) && @screen.show_pointer_handler
          @screen.show_pointer_handler.call
        end
      when 'cell-alpha'
        # OSC 7772 `cell-alpha;<float>` — set the paint alpha applied to
        # subsequent put_char cells. Drives fade-in / fade-out animations
        # from a child process. Lives outside SGR so an inline `\e[0m`
        # inside the faded region doesn't snap alpha back to opaque.
        # Unparseable values (no Float, empty) silently no-op.
        raw = (args || '').strip
        if @screen.respond_to?(:set_paint_alpha) && !raw.empty?
          begin
            @screen.set_paint_alpha(Float(raw))
          rescue ArgumentError, TypeError
            # garbage in; leave alpha untouched
          end
        end
      end
    end

    def parse_bg_gradient_args(args)
      params = {type: :linear, angle: 0.0, colors: []}
      args.split(':').each do |pair|
        k, v = pair.split('=', 2)
        next unless v
        case k
        when 'type'
          params[:type] = v.to_sym
        when 'angle'
          params[:angle] = v.to_f
        when 'colors'
          params[:colors] = v.split(',').map { |hex| parse_hex_color(hex) }.compact
        end
      end
      return nil if params[:colors].size < 2
      params
    end

    # Parse `color=#rrggbb:rect=r1,c1,r2,c2` into
    # `{rect: [r1,c1,r2,c2], color: [r,g,b,a]}`. Returns nil if
    # either field is missing or malformed; the renderer clamps the
    # rect to the pane bounds, so out-of-range values are tolerated.
    def parse_bg_fill_args(args)
      color = nil
      rect = nil
      args.split(':').each do |pair|
        k, v = pair.split('=', 2)
        next unless v
        case k
        when 'color'
          color = parse_hex_color(v)
        when 'rect'
          parts = v.split(',').map(&:to_i)
          rect = parts if parts.size == 4
        end
      end
      return nil unless color && rect
      {rect: rect, color: color}
    end

    # Accepts "#rrggbb", "#rgb", or "#rrggbbaa". Returns [r, g, b, a]
    # in 0.0..1.0, or nil on parse failure.
    def parse_hex_color(hex)
      str = hex.delete_prefix('#')
      case str.length
      when 3
        r, g, b = str.chars.map { |c| (c * 2).to_i(16) / 255.0 }
        [r, g, b, 1.0]
      when 6
        r = str[0, 2].to_i(16) / 255.0
        g = str[2, 2].to_i(16) / 255.0
        b = str[4, 2].to_i(16) / 255.0
        [r, g, b, 1.0]
      when 8
        r = str[0, 2].to_i(16) / 255.0
        g = str[2, 2].to_i(16) / 255.0
        b = str[4, 2].to_i(16) / 255.0
        a = str[6, 2].to_i(16) / 255.0
        [r, g, b, a]
      end
    end

    # OSC 777 — VTE-style notifications:
    #   \e]777;notify;<title>;<message>\a
    # Some emitters omit the body, sending only a title.
    def dispatch_osc777(rest)
      parts = rest.split(';', 3)
      return unless parts[0] == 'notify'
      title   = parts[1] || ''
      message = parts[2] || ''
      deliver_notification(title.empty? ? nil : title, message)
    end

    # Hand off to whatever the host wired into `screen.notification_handler`.
    # Title is nil when the emitter (OSC 9) didn't supply one — the
    # host typically falls back to the pane title or "Echoes". A
    # missing handler is a no-op so the parser never raises on
    # non-GUI tests.
    def deliver_notification(title, message)
      return unless @screen.respond_to?(:notification_handler) && @screen.notification_handler
      @screen.notification_handler.call(title, message)
    end

    def dispatch_osc133(rest)
      return unless @screen.respond_to?(:osc133_mark)
      parts = rest.split(';')
      case parts[0]
      when 'A' then @screen.osc133_mark(:prompt_start)
      when 'B' then @screen.osc133_mark(:prompt_end)
      when 'C' then @screen.osc133_mark(:command_start)
      when 'D' then @screen.osc133_mark(:command_end, exit_code: parts[1]&.to_i)
      end
    end

    def dispatch_osc52(rest)
      _selection, data = rest.split(';', 2)
      return unless data

      if data == '?'
        # Query clipboard — respond with current clipboard content
        if @writer && @screen.respond_to?(:clipboard_content)
          content = @screen.clipboard_content
          if content
            encoded = [content].pack('m0')
            @writer.call("\e]52;c;#{encoded}\e\\")
          end
        end
      else
        # Set clipboard
        decoded = data.unpack1('m')
        decoded.force_encoding('UTF-8')
        @screen.set_clipboard(decoded) if @screen.respond_to?(:set_clipboard)
      end
    end

    # Finals that have a meaning with the `?` private flag here (h/l
    # are DECSET/DECRST; n keeps its current handling). Any other
    # private sequence (`\e[?4m` XTQMODKEYS, `\e[?1r` XTRESTORE,
    # `\e[?1049s` XTSAVE) is ignored instead of running as its plain
    # ANSI meaning.
    PRIVATE_FLAG_FINALS = %w[h l n u m].freeze
    # Likewise for intermediates: only `!p` (DECSTR) and ` q`
    # (DECSCUSR) are implemented; `\e[2 @` (SL) must not run as ICH,
    # nor `\e[…$r` (DECCARA) as DECSTBM.
    INTERMEDIATE_FINALS = %w[p q].freeze

    def dispatch_csi(final)
      if @csi_prefix
        params = collect_params
        if @csi_prefix == 0x3E && final == 'c'
          dispatch_da2(params)
        elsif final == 'u'
          dispatch_keyboard_flags(@csi_prefix, params)
        elsif @csi_prefix == 0x3E && final == 'm'
          dispatch_xtmodkeys(params)
        end
        return
      end
      return if @private_flag && !PRIVATE_FLAG_FINALS.include?(final)
      return if @csi_intermediate && !INTERMEDIATE_FINALS.include?(final)

      params = collect_params

      case final
      when 'A' then @screen.move_cursor_up(params[0] || 1)
      when 'B' then @screen.move_cursor_down(params[0] || 1)
      when 'C' then @screen.move_cursor_forward(params[0] || 1)
      when 'D' then @screen.move_cursor_backward(params[0] || 1)
      when 'E' then @screen.move_cursor_next_line(params[0] || 1)
      when 'F' then @screen.move_cursor_prev_line(params[0] || 1)
      when 'H', 'f' then @screen.move_cursor((params[0] || 1) - 1, (params[1] || 1) - 1)
      when 'G', '`' then @screen.move_cursor(@screen.cursor.row, (params[0] || 1) - 1)
      when 'd' then @screen.move_cursor((params[0] || 1) - 1, @screen.cursor.col)
      when 'J' then @screen.erase_in_display(params[0] || 0)
      when 'K' then @screen.erase_in_line(params[0] || 0)
      when 'L' then @screen.insert_lines(params[0] || 1)
      when 'M' then @screen.delete_lines(params[0] || 1)
      when 'P' then @screen.delete_chars(params[0] || 1)
      when '@' then @screen.insert_chars(params[0] || 1)
      when 'X' then @screen.erase_chars(params[0] || 1)
      when 'Z' then @screen.backward_tab(params[0] || 1)
      when 'b' then @screen.repeat_char(params[0] || 1)
      when 'S' then @screen.scroll_up(params[0] || 1)
      when 'T' then @screen.scroll_down(params[0] || 1)
      when 'm'
        if @private_flag
          # XTQMODKEYS: CSI ? 4 m asks for the modifyOtherKeys level.
          @writer&.call("\e[>4;#{@screen.modify_other_keys}m") if params[0] == 4
        else
          @screen.set_graphics(collect_sgr_params)
        end
      when 'r'
        # DECSTBM: 0 or omitted means the default for both ends.
        top    = params[0].to_i
        bottom = params[1].to_i
        top    = 1 if top < 1
        bottom = @screen.rows if bottom < 1
        @screen.set_scroll_region(top - 1, bottom - 1)
      when 's' then @screen.save_cursor
      when 'u'
        if @private_flag
          @writer&.call("\e[?#{@screen.keyboard_flags}u")
        else
          @screen.restore_cursor
        end
      when 'g' then @screen.clear_tab_stop(params[0] || 0)
      when 'c' then dispatch_da(params)
      when 'n' then dispatch_dsr(params)
      when 'p' then @screen.soft_reset if @csi_intermediate == '!'
      when 'q' then @screen.cursor_style = (params[0] || 0) if @csi_intermediate == ' '
      when 't' then dispatch_window_ops(params)
      when 'h' then dispatch_mode_set(params)
      when 'l' then dispatch_mode_reset(params)
      end
    end

    def dispatch_mode_set(params)
      unless @private_flag
        params.each do |p|
          case p
          when 4 then @screen.insert_mode = true
          end
        end
        return
      end

      params.each do |p|
        case p
        when 1 then @screen.application_cursor_keys = true
        when 6 then @screen.origin_mode = true
        when 7 then @screen.auto_wrap = true
        when 25 then @screen.show_cursor
        when 9 then @screen.mouse_tracking = :x10
        when 1000 then @screen.mouse_tracking = :normal
        when 1002 then @screen.mouse_tracking = :button_event
        when 1003 then @screen.mouse_tracking = :any_event
        when 1006 then @screen.mouse_encoding = :sgr
        when 1007 then @screen.alternate_scroll = true
        when 1004 then @screen.focus_reporting = true
        when 2004 then @screen.bracketed_paste_mode = true
        when 2026 then @screen.sync_active = true
        when 1049
          @screen.save_cursor
          @screen.switch_to_alt_screen
        when 47, 1047
          @screen.switch_to_alt_screen
        end
      end
    end

    def dispatch_mode_reset(params)
      unless @private_flag
        params.each do |p|
          case p
          when 4 then @screen.insert_mode = false
          end
        end
        return
      end

      params.each do |p|
        case p
        when 1 then @screen.application_cursor_keys = false
        when 6 then @screen.origin_mode = false
        when 7 then @screen.auto_wrap = false
        when 25 then @screen.hide_cursor
        when 9, 1000, 1002, 1003 then @screen.mouse_tracking = :off
        when 1006 then @screen.mouse_encoding = :default
        when 1007 then @screen.alternate_scroll = false
        when 1004 then @screen.focus_reporting = false
        when 2004 then @screen.bracketed_paste_mode = false
        when 2026 then @screen.sync_active = false
        when 1049
          @screen.switch_to_main_screen
          @screen.restore_cursor
        when 47, 1047
          @screen.switch_to_main_screen
        end
      end
    end

    def dispatch_da(params)
      return unless @writer
      return unless params[0].nil? || params[0] == 0

      # VT220 with ANSI color support
      @writer.call("\e[?62;22c")
    end

    # kitty keyboard protocol: CSI > flags u pushes, CSI < n u pops,
    # CSI = flags ; mode u sets. (CSI ? u, the query, is handled with
    # the other private-flag finals.)
    def dispatch_keyboard_flags(prefix, params)
      case prefix
      when 0x3E then @screen.push_keyboard_flags(params[0] || 0)
      when 0x3C then @screen.pop_keyboard_flags(params[0] || 1)
      when 0x3D then @screen.set_keyboard_flags(params[0] || 0, params[1] || 1)
      end
    end

    # XTMODKEYS: CSI > 4 ; level m sets modifyOtherKeys; CSI > 4 m and
    # a bare CSI > m reset it. The other resources (modifyCursorKeys,
    # modifyFunctionKeys, ...) are ignored.
    def dispatch_xtmodkeys(params)
      if params.all?(&:nil?)
        @screen.modify_other_keys = 0
      elsif params[0] == 4
        @screen.modify_other_keys = params[1] || 0
      end
    end

    def dispatch_da2(params)
      return unless @writer
      return unless params[0].nil? || params[0] == 0

      # Report as VT220 (type 1), version 0.1.0 → 100, ROM cartridge 0
      @writer.call("\e[>1;100;0c")
    end

    def dispatch_dsr(params)
      return unless @writer

      case params[0]
      when 5
        @writer.call("\e[0n")
      when 6
        row = @screen.cursor.row + 1
        col = @screen.cursor.col + 1
        @writer.call("\e[#{row};#{col}R")
      end
    end

    def dispatch_window_ops(params)
      case params[0]
      when 14
        # Report window size in pixels
        if @writer
          px_height = (@screen.rows * @screen.cell_pixel_height).to_i
          px_width = (@screen.cols * @screen.cell_pixel_width).to_i
          @writer.call("\e[4;#{px_height};#{px_width}t")
        end
      when 18
        # Report text area size in characters
        @writer&.call("\e[8;#{@screen.rows};#{@screen.cols}t")
      when 22
        # Push title
        @screen.push_title if params[1] == 0 || params[1] == 2 || params[1].nil?
      when 23
        # Pop title
        @screen.pop_title if params[1] == 0 || params[1] == 2 || params[1].nil?
      end
    end

    def collect_params
      raw = @params + [@current_param]
      raw.map { |s| s.empty? ? nil : s.to_i }
    end

    # For SGR (m), return params that may contain colon sub-parameters.
    # Each element is either an Integer or an Array of (Integer|nil) for sub-params.
    def collect_sgr_params
      raw = @params + [@current_param]
      raw.map do |s|
        if s.include?(':')
          s.split(':').map { |p| p.empty? ? nil : p.to_i }
        else
          s.empty? ? nil : s.to_i
        end
      end
    end
  end
end
