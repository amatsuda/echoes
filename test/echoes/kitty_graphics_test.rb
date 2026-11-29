# frozen_string_literal: true

require "test_helper"
require "echoes/kitty_graphics"
class Echoes::KittyGraphicsTest < Test::Unit::TestCase
  def setup
    @state  = {chunks: {}, cache: {}}
    @screen = StubScreen.new
    @writer = ->(s) { @writes << s }
    @writes = []
  end

  def b64(s)
    [s].pack('m0')
  end

  # --- option parsing ---

  test "parse_options splits comma-separated key=value pairs" do
    opts = Echoes::KittyGraphics.parse_options('a=T,f=100,i=42')
    assert_equal 'T',   opts['a']
    assert_equal '100', opts['f']
    assert_equal '42',  opts['i']
  end

  test "parse_options keeps later values when keys repeat" do
    opts = Echoes::KittyGraphics.parse_options('a=T,a=p')
    assert_equal 'p', opts['a']
  end

  test "parse_options handles missing values as empty strings" do
    opts = Echoes::KittyGraphics.parse_options('a=T,k')
    assert_equal '', opts['k']
  end

  test "parse_options is empty for empty input" do
    assert_equal({}, Echoes::KittyGraphics.parse_options(''))
  end

  # --- chunk assembly ---

  test "single chunk (no m=) returns immediately" do
    assembled = Echoes::KittyGraphics.assemble_chunk(@state, 'i=1,f=100', 'AAAA')
    refute_nil assembled
    opts, payload = assembled
    assert_equal '1',    opts['i']
    assert_equal 'AAAA', payload
    assert_empty @state[:chunks]
  end

  test "m=1 chunks buffer until m=0 closes the image" do
    a = Echoes::KittyGraphics.assemble_chunk(@state, 'i=7,f=100,m=1', 'AAAA')
    assert_nil a, "first m=1 chunk shouldn't return assembled payload"
    b = Echoes::KittyGraphics.assemble_chunk(@state, 'i=7,m=1', 'BBBB')
    assert_nil b
    c = Echoes::KittyGraphics.assemble_chunk(@state, 'i=7,m=0', 'CCCC')
    refute_nil c
    opts, payload = c
    # Final-options should preserve the first-chunk options like f=
    assert_equal '100', opts['f']
    assert_equal 'AAAABBBBCCCC', payload
    assert_empty @state[:chunks], "chunk buffer should be drained after m=0"
  end

  test "different ids accumulate independently" do
    Echoes::KittyGraphics.assemble_chunk(@state, 'i=1,m=1', 'X')
    Echoes::KittyGraphics.assemble_chunk(@state, 'i=2,m=1', 'Y')
    a = Echoes::KittyGraphics.assemble_chunk(@state, 'i=1,m=0', 'Z')
    refute_nil a
    assert_equal 'XZ', a[1]
    refute_empty @state[:chunks], "id 2 should still be buffering"
  end

  # --- payload decoding (base64) ---

  test "decode_payload base64-decodes valid input" do
    bytes = Echoes::KittyGraphics.decode_payload(b64("hello"))
    assert_equal 'hello', bytes
  end

  test "decode_payload tolerates whitespace from line-wrapped input" do
    encoded = b64("hello world")
    wrapped = encoded.scan(/.{1,4}/).join("\n")
    assert_equal 'hello world', Echoes::KittyGraphics.decode_payload(wrapped)
  end

  test "decode_payload returns empty string for empty input" do
    assert_equal '', Echoes::KittyGraphics.decode_payload('')
  end

  test "decode_payload accepts unpadded base64 (kitty spec lets senders omit padding)" do
    # kitten icat --transfer-mode stream chunks base64 at arbitrary
    # byte boundaries; the assembled payload across m=1 chunks can
    # end mid-quad. Without auto-pad we'd silently EBADPNG every
    # image whose total base64 length isn't a multiple of 4.
    original = "Hello, World!"  # base64-encodes to "SGVsbG8sIFdvcmxkIQ==" (20 chars w/ padding)
    encoded = [original].pack('m0').delete('=')  # 18 chars, no padding
    assert_equal original, Echoes::KittyGraphics.decode_payload(encoded)
    # And the 1-byte-short case (3 extra chars):
    encoded3 = [original + "!"].pack('m0').delete('=')
    assert_equal(original + "!", Echoes::KittyGraphics.decode_payload(encoded3))
  end

  test "decode_payload returns nil on bogus input" do
    assert_nil Echoes::KittyGraphics.decode_payload('!!!not base64!!!')
  end

  # --- dispatch (action handling) ---

  test "a=T with PNG payload caches and displays via screen" do
    image_bytes = StubScreen::TINY_PNG_BYTES  # tiny synthetic image (no real PNG decode in this stub)
    Echoes::KittyGraphics.stub_decoder(image_bytes => {rgba: 'RGBARGBA', width: 2, height: 1}) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,i=9,f=100",
                                         b64(image_bytes),
                                         screen: @screen, writer: @writer)
    end
    assert_equal 1, @screen.images.size
    assert_equal 2, @screen.images[0][:width]
    assert_includes @state[:cache], '9'
    assert_includes @writes.first, 'OK'
  end

  test "animated image hash from decoder reaches the screen unchanged" do
    image_bytes = StubScreen::TINY_PNG_BYTES
    fake_rep = Object.new
    animated = {
      animated: true,
      rep: fake_rep,
      width: 40,
      height: 40,
      frame_count: 4,
      frame_durations: [0.05, 0.05, 0.05, 0.05],
      current_frame: 0,
      cg_image: nil,
      last_advance_monotonic_s: nil,
    }
    Echoes::KittyGraphics.stub_decoder(image_bytes => animated) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,i=42,f=100",
                                         b64(image_bytes),
                                         screen: @screen, writer: @writer)
    end
    img = @screen.images[0][:image]
    assert img[:animated], "screen should see the animated flag"
    assert_equal 4, img[:frame_count]
    assert_equal fake_rep, img[:rep]
  end

  test "z= flows through to put_kitty_image as z_index" do
    image_bytes = StubScreen::TINY_PNG_BYTES
    Echoes::KittyGraphics.stub_decoder(image_bytes => {rgba: 'X', width: 1, height: 1}) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,i=1,f=100,z=-1",
                                         b64(image_bytes),
                                         screen: @screen, writer: @writer)
    end
    assert_equal(-1, @screen.images[0][:z_index])
  end

  test "z= absent defaults to z_index 0" do
    image_bytes = StubScreen::TINY_PNG_BYTES
    Echoes::KittyGraphics.stub_decoder(image_bytes => {rgba: 'X', width: 1, height: 1}) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,i=2,f=100",
                                         b64(image_bytes),
                                         screen: @screen, writer: @writer)
    end
    assert_equal 0, @screen.images[0][:z_index]
  end

  test "a=t caches the image but does not display it" do
    image_bytes = StubScreen::TINY_PNG_BYTES
    Echoes::KittyGraphics.stub_decoder(image_bytes => {rgba: 'RGBA', width: 1, height: 1}) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=t,i=3,f=100",
                                         b64(image_bytes),
                                         screen: @screen, writer: @writer)
    end
    assert_empty @screen.images, "a=t shouldn't push to the screen"
    assert_includes @state[:cache], '3'
  end

  test "t=f reads the file at the (base64-encoded) path and displays it" do
    require 'tmpdir'
    Dir.mktmpdir do |dir|
      png_path = File.join(dir, 'snap.png')
      File.binwrite(png_path, "PNGBYTES-FROM-FILE")
      Echoes::KittyGraphics.stub_decoder("PNGBYTES-FROM-FILE" => {rgba: 'X', width: 7, height: 5}) do
        Echoes::KittyGraphics.handle_chunk(@state, "a=T,t=f,i=1,f=100",
                                            b64(png_path),
                                            screen: @screen, writer: @writer)
      end
      assert_equal 1, @screen.images.size
      assert_equal 7, @screen.images.first[:width]
      assert File.exist?(png_path), "t=f should leave the file in place"
    end
  end

  test "t=t reads the file then deletes it" do
    require 'tmpdir'
    Dir.mktmpdir do |dir|
      png_path = File.join(dir, 'tty-graphics-protocol-tmp.png')
      File.binwrite(png_path, "TMP-PNG")
      Echoes::KittyGraphics.stub_decoder("TMP-PNG" => {rgba: 'Y', width: 2, height: 2}) do
        Echoes::KittyGraphics.handle_chunk(@state, "a=T,t=t,i=2,f=100",
                                            b64(png_path),
                                            screen: @screen, writer: @writer)
      end
      assert_equal 1, @screen.images.size
      refute File.exist?(png_path), "t=t should unlink the file after reading"
    end
  end

  # A directory outside every temp root, created inside the repo's
  # test/ dir and removed afterwards.
  def with_non_temp_dir
    Dir.mktmpdir('kitty-outside', __dir__) { |dir| yield dir }
  end

  test "t=f reads a regular file outside the temp directories, as the spec allows" do
    with_non_temp_dir do |dir|
      path = File.join(dir, 'slide.png')
      File.binwrite(path, "SLIDE")
      Echoes::KittyGraphics.stub_decoder("SLIDE" => {rgba: 'S', width: 3, height: 3}) do
        Echoes::KittyGraphics.handle_chunk(@state, "a=T,t=f,i=5,f=100", b64(path),
                                            screen: @screen, writer: @writer)
      end
      assert_equal 1, @screen.images.size
      assert File.exist?(path), "t=f leaves the file in place"
    end
  end

  test "t=f refuses a special file with the same error as a missing one" do
    Echoes::KittyGraphics.handle_chunk(@state, "a=T,t=f,i=5,f=100", b64('/dev/null'),
                                        screen: @screen, writer: @writer)
    assert_empty @screen.images
    assert_includes @writes.first, 'ENOENT'
  end

  test "t=f refuses paths under the sensitive system directories before opening them" do
    %w[/proc/self/mem /sys/kernel /dev/stdin /dev].each do |path|
      assert Echoes::KittyGraphics.sensitive_path?(path), path
    end
    %w[/tmp/x /Users/me/devices.png /procfs].each do |path|
      refute Echoes::KittyGraphics.sensitive_path?(path), path
    end
  end

  test "t=t refuses to delete a file outside the temp directories" do
    with_non_temp_dir do |dir|
      path = File.join(dir, 'tty-graphics-protocol-thesis.png')
      File.binwrite(path, "THESIS")
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,t=t,i=6,f=100", b64(path),
                                          screen: @screen, writer: @writer)
      assert_empty @screen.images
      assert File.exist?(path), "t=t must not unlink a file outside the temp dirs"
    end
  end

  test "t=t refuses a temp file without the tty-graphics-protocol marker" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'plain.png')
      File.binwrite(path, "PLAIN")
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,t=t,i=7,f=100", b64(path),
                                          screen: @screen, writer: @writer)
      assert_empty @screen.images
      assert File.exist?(path)
    end
  end

  test "t=f follows a symlink, as the spec requires" do
    with_non_temp_dir do |outside|
      target = File.join(outside, 'real.png')
      File.binwrite(target, "REAL")
      Dir.mktmpdir do |dir|
        link = File.join(dir, 'link.png')
        File.symlink(target, link)
        Echoes::KittyGraphics.stub_decoder("REAL" => {rgba: 'R', width: 4, height: 4}) do
          Echoes::KittyGraphics.handle_chunk(@state, "a=T,t=f,i=8,f=100", b64(link),
                                              screen: @screen, writer: @writer)
        end
        assert_equal 1, @screen.images.size
      end
    end
  end

  test "t=t still refuses a symlink into the temp directories, since it would delete through it" do
    with_non_temp_dir do |outside|
      target = File.join(outside, 'tty-graphics-protocol-real.png')
      File.binwrite(target, "REAL")
      Dir.mktmpdir do |dir|
        link = File.join(dir, 'tty-graphics-protocol-link.png')
        File.symlink(target, link)
        Echoes::KittyGraphics.handle_chunk(@state, "a=T,t=t,i=8,f=100", b64(link),
                                            screen: @screen, writer: @writer)
        assert_empty @screen.images
        assert File.exist?(target)
      end
    end
  end

  test "t=f refuses a file over the size cap" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, 'huge.png')
      File.open(path, 'wb') { |f| f.truncate(Echoes::KittyGraphics::FILE_TRANSMISSION_MAX_BYTES + 1) }
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,t=f,i=9,f=100", b64(path),
                                          screen: @screen, writer: @writer)
      assert_empty @screen.images
      assert_includes @writes.first, 'ENOENT'
    end
  end

  test "t=f with a missing path responds with ENOENT" do
    # resolve_transmission returns nil → decode_image never runs, so
    # we don't need a stub here.
    Echoes::KittyGraphics.handle_chunk(@state, "a=T,t=f,i=4,f=100",
                                        b64('/nonexistent/path/to/image.png'),
                                        screen: @screen, writer: @writer)
    assert_empty @screen.images
    assert_includes @writes.first, 'ENOENT'
  end

  test "f=24 (raw RGB) routes to the raw decoder with s= / v= as dimensions" do
    rgb = ("\xFF\x00\x00" * 6).b   # 3x2 red
    captured = nil
    replacement = ->(bytes, format, opts = {}, screen: nil) {
      captured = [bytes, format, opts['s'], opts['v']]
      {rgba: "RGBA" * 6, width: 3, height: 2}
    }
    Echoes::KittyGraphics.with_decoder(replacement) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,f=24,s=3,v=2,i=11",
                                         b64(rgb),
                                         screen: @screen, writer: @writer)
    end
    assert_equal [rgb, '24', '3', '2'], captured
    assert_equal 1, @screen.images.size
    assert_equal 3, @screen.images.first[:width]
  end

  test "f=32 (raw RGBA) routes to the raw decoder with s= / v= as dimensions" do
    rgba = ("\xFF\x00\x00\xFF" * 4).b  # 2x2 red
    captured = nil
    replacement = ->(bytes, format, opts = {}, screen: nil) {
      captured = [bytes, format, opts['s'], opts['v']]
      {rgba: rgba, width: 2, height: 2}
    }
    Echoes::KittyGraphics.with_decoder(replacement) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,f=32,s=2,v=2,i=12",
                                         b64(rgba),
                                         screen: @screen, writer: @writer)
    end
    assert_equal [rgba, '32', '2', '2'], captured
    assert_equal 1, @screen.images.size
    assert_equal 2, @screen.images.first[:width]
  end

  test "t=s (shared memory) is not supported and responds with ENOENT" do
    Echoes::KittyGraphics.handle_chunk(@state, "a=T,t=s,i=5,f=100",
                                        b64('/dev/shm/whatever'),
                                        screen: @screen, writer: @writer)
    assert_empty @screen.images
    assert_includes @writes.first, 'ENOENT'
  end

  test "a=p displays a cached image without re-decoding" do
    @state[:cache]['5'] = {rgba: 'PIX', width: 4, height: 4}
    Echoes::KittyGraphics.handle_chunk(@state, "a=p,i=5", '',
                                       screen: @screen, writer: @writer)
    assert_equal 1, @screen.images.size
    assert_equal 4, @screen.images[0][:width]
  end

  test "image cache holds up to CACHE_LIMIT images (slide-deck capacity)" do
    image_bytes = StubScreen::TINY_PNG_BYTES
    Echoes::KittyGraphics.stub_decoder(image_bytes => {rgba: 'X', width: 1, height: 1}) do
      # Upload one fewer than the limit — every entry should be cached.
      (Echoes::KittyGraphics::CACHE_LIMIT - 1).times do |i|
        Echoes::KittyGraphics.handle_chunk(@state, "a=t,i=#{i + 1},f=100,q=2",
                                           b64(image_bytes),
                                           screen: @screen, writer: @writer)
      end
      assert_equal Echoes::KittyGraphics::CACHE_LIMIT - 1, @state[:cache].size
      assert(@state[:cache].key?('1'), "first upload must still be cached at one below the limit")
    end
  end

  test "image cache LRU-evicts only when over the limit (oldest goes)" do
    image_bytes = StubScreen::TINY_PNG_BYTES
    Echoes::KittyGraphics.stub_decoder(image_bytes => {rgba: 'X', width: 1, height: 1}) do
      # Upload one PAST the limit; the oldest (id 1) gets shifted out,
      # the newest stays.
      (Echoes::KittyGraphics::CACHE_LIMIT + 1).times do |i|
        Echoes::KittyGraphics.handle_chunk(@state, "a=t,i=#{i + 1},f=100,q=2",
                                           b64(image_bytes),
                                           screen: @screen, writer: @writer)
      end
      assert_equal Echoes::KittyGraphics::CACHE_LIMIT, @state[:cache].size
      assert(!@state[:cache].key?('1'), 'oldest entry should have been LRU-evicted')
      assert(@state[:cache].key?((Echoes::KittyGraphics::CACHE_LIMIT + 1).to_s),
             'newest entry should still be cached')
    end
  end

  test "a=p without a cached image responds with ENOENT" do
    Echoes::KittyGraphics.handle_chunk(@state, "a=p,i=99", '',
                                       screen: @screen, writer: @writer)
    assert_empty @screen.images
    assert_includes @writes.first, 'ENOENT'
  end

  test "q=2 suppresses all responses" do
    image_bytes = StubScreen::TINY_PNG_BYTES
    Echoes::KittyGraphics.stub_decoder(image_bytes => {rgba: 'X', width: 1, height: 1}) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,i=1,q=2",
                                         b64(image_bytes),
                                         screen: @screen, writer: @writer)
    end
    assert_empty @writes
  end

  test "q=2 on the first chunk of a multi-chunk frame still suppresses the reply" do
    # kitten icat declares q=2 once on the first chunk and lets
    # subsequent chunks omit it. Make sure assemble_chunk carries
    # it through so the final dispatch sees the suppression flag.
    image_bytes = StubScreen::TINY_PNG_BYTES
    Echoes::KittyGraphics.stub_decoder(image_bytes => {rgba: 'X', width: 1, height: 1}) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,i=42,q=2,m=1",
                                         b64(image_bytes[0, 4]),
                                         screen: @screen, writer: @writer)
      Echoes::KittyGraphics.handle_chunk(@state, "i=42,m=1",
                                         b64(image_bytes[4..-1] || ''),
                                         screen: @screen, writer: @writer)
      Echoes::KittyGraphics.handle_chunk(@state, "i=42,m=0", '',
                                         screen: @screen, writer: @writer)
    end
    assert_empty @writes, "q=2 from the first chunk must survive assembly"
  end

  test "q=1 suppresses success but not errors" do
    image_bytes = StubScreen::TINY_PNG_BYTES
    Echoes::KittyGraphics.stub_decoder(image_bytes => {rgba: 'X', width: 1, height: 1}) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,i=1,q=1",
                                         b64(image_bytes),
                                         screen: @screen, writer: @writer)
    end
    assert_empty @writes
    Echoes::KittyGraphics.handle_chunk(@state, "a=p,i=999,q=1", '',
                                       screen: @screen, writer: @writer)
    assert_includes @writes.first, 'ENOENT'
  end

  test "o=z (zlib) inflates the payload before decoding" do
    require 'zlib'
    raw       = ("\xFF\x00\x00" * 6).b   # 3x2 raw RGB
    deflated  = Zlib::Deflate.deflate(raw)
    captured  = nil
    replacement = ->(bytes, format, opts = {}, screen: nil) {
      captured = [bytes, format]
      {rgba: "RGBA" * 6, width: 3, height: 2}
    }
    Echoes::KittyGraphics.with_decoder(replacement) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,f=24,o=z,s=3,v=2,i=21",
                                         b64(deflated),
                                         screen: @screen, writer: @writer)
    end
    assert_equal raw, captured[0], "decoder must see inflated bytes, not deflated"
    assert_equal '24', captured[1]
    assert_equal 1, @screen.images.size
  end

  test "SVG payload routes through SvgRenderer with c=/r= × cell_px as target" do
    captured = nil
    svg = %(<svg xmlns="http://www.w3.org/2000/svg"/>).b
    with_svg_renderer_stub(->(bytes, width:, height:) {
      captured = [bytes, width, height]
      {rgba: ('X' * width * height * 4).b, width: width, height: height}
    }) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,c=10,r=5,i=42",
                                         b64(svg),
                                         screen: @screen, writer: @writer)
    end
    # 10 cells × 8.0 cell_w = 80 px; 5 × 16.0 = 80 px.
    assert_equal [svg, 80, 80], captured
    assert_equal 1, @screen.images.size
  end

  test "SVG payload falls back to intrinsic size when no c=/r= or s=/v= given" do
    captured = nil
    svg = %(<svg width="200" height="100" xmlns="http://www.w3.org/2000/svg"/>).b
    with_svg_renderer_stub(->(_bytes, width:, height:) {
      captured = [width, height]
      {rgba: ('X' * width * height * 4).b, width: width, height: height}
    }) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,i=43", b64(svg),
                                         screen: @screen, writer: @writer)
    end
    assert_equal [200, 100], captured
  end

  test "SVG payload prefers s=/v= explicit pixels over c=/r=" do
    captured = nil
    svg = %(<svg xmlns="http://www.w3.org/2000/svg"/>).b
    with_svg_renderer_stub(->(_bytes, width:, height:) {
      captured = [width, height]
      {rgba: ('X' * width * height * 4).b, width: width, height: height}
    }) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,s=300,v=200,c=10,r=5,i=44",
                                         b64(svg),
                                         screen: @screen, writer: @writer)
    end
    assert_equal [300, 200], captured
  end

  def with_svg_renderer_stub(stub)
    require 'echoes/svg_renderer'
    real = Echoes::SvgRenderer.method(:rasterize)
    TestHelpers.replace_singleton_method(Echoes::SvgRenderer, :rasterize, &stub)
    yield
  ensure
    TestHelpers.replace_singleton_method(Echoes::SvgRenderer, :rasterize, &real) if real
  end

  test "path-only SVG renders through the CG fast path end-to-end" do
    # No stub: SvgRenderer dispatches to the real SvgCgRenderer.
    svg = %(<svg width="20" height="20"><rect width="20" height="20" fill="red"/></svg>).b
    Echoes::KittyGraphics.handle_chunk(@state, "a=T,s=20,v=20,i=70", b64(svg),
                                       screen: @screen, writer: @writer)
    assert_equal 1, @screen.images.size
    img = @screen.images.first
    assert_equal 20, img[:width]
    assert_equal 20, img[:height]
    assert_equal 20 * 20 * 4, img[:rgba].bytesize
    r, _, _, a = img[:rgba].byteslice(0, 4).bytes
    assert_in_delta 255, r, 4
    assert_in_delta 255, a, 4
  end

  test "SVG with text bails CG fast path and reaches the WKWebView backend" do
    require 'echoes/svg_cg_renderer'
    require 'echoes/svg_renderer'

    cg_called = false
    wk_called = false
    cg_real = Echoes::SvgCgRenderer.method(:rasterize)
    TestHelpers.replace_singleton_method(Echoes::SvgCgRenderer, :rasterize) do |bytes, width:, height:|
      cg_called = true
      cg_real.call(bytes, width: width, height: height)   # nil on <text>
    end
    sr_real = Echoes::SvgRenderer.method(:rasterize)
    TestHelpers.replace_singleton_method(Echoes::SvgRenderer, :rasterize) do |bytes, width:, height:|
      fast = Echoes::SvgCgRenderer.rasterize(bytes, width: width, height: height)
      next fast if fast
      wk_called = true
      {rgba: ("\xFF" * (width * height * 4)).b, width: width, height: height}
    end

    begin
      svg = %(<svg width="10" height="10"><text>hi</text></svg>).b
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,s=10,v=10,i=71", b64(svg),
                                         screen: @screen, writer: @writer)
    ensure
      TestHelpers.replace_singleton_method(Echoes::SvgCgRenderer, :rasterize, &cg_real)
      TestHelpers.replace_singleton_method(Echoes::SvgRenderer, :rasterize, &sr_real)
    end

    assert cg_called, "CG fast path should have been attempted first"
    assert wk_called, "WKWebView fallback should have been reached after CG returned nil"
  end

  test "o=z with a corrupt stream responds with EBADDATA" do
    Echoes::KittyGraphics.handle_chunk(@state, "a=T,f=24,o=z,s=2,v=1,i=22",
                                       b64("not a zlib stream"),
                                       screen: @screen, writer: @writer)
    assert_empty @screen.images
    assert_includes @writes.first, 'EBADDATA'
  end

  test "a=q (capability probe) replies OK for supported format/transmission" do
    # kitten icat sends roughly this as its detection probe
    Echoes::KittyGraphics.handle_chunk(@state, "a=q,i=31,s=1,v=1,f=24,t=d",
                                       b64("AAA"),
                                       screen: @screen, writer: @writer)
    assert_empty @screen.images, "a=q must not display anything"
    assert_includes @writes.first, 'i=31'
    assert_includes @writes.first, 'OK'
  end

  test "a=q replies EBADF for an unsupported format" do
    Echoes::KittyGraphics.handle_chunk(@state, "a=q,i=7,f=999,t=d",
                                       b64("AAA"),
                                       screen: @screen, writer: @writer)
    assert_includes @writes.first, 'EBADF'
  end

  test "a=q replies EBADF for an unsupported transmission medium" do
    Echoes::KittyGraphics.handle_chunk(@state, "a=q,i=8,f=24,t=s",
                                       b64("/dev/shm/x"),
                                       screen: @screen, writer: @writer)
    assert_includes @writes.first, 'EBADF'
  end

  test "a=q replies EBADF for an unsupported compression method" do
    Echoes::KittyGraphics.handle_chunk(@state, "a=q,i=9,f=24,o=xz",
                                       b64("AAA"),
                                       screen: @screen, writer: @writer)
    assert_includes @writes.first, 'EBADF'
  end

  test "a=d (no d= specifier) clears every placement, keeping the cache" do
    @state[:cache]['7'] = {rgba: 'X', width: 1, height: 1}
    @screen.placements << {image_id: '7', anchor_row: 0, anchor_col: 0,
                            cell_cols: 1, cell_rows: 1, x_off: 0, y_off: 0,
                            image: @state[:cache]['7']}
    @screen.placements << {image_id: '8', anchor_row: 2, anchor_col: 2,
                            cell_cols: 1, cell_rows: 1, x_off: 0, y_off: 0,
                            image: {rgba: 'Y', width: 1, height: 1}}
    Echoes::KittyGraphics.handle_chunk(@state, "a=d", '',
                                       screen: @screen, writer: @writer)
    assert_empty @screen.placements
    assert_includes @state[:cache], '7', "lowercase / default d-selector keeps images"
  end

  test "a=d,d=A clears placements AND drops the bitmap cache" do
    @state[:cache]['7'] = {rgba: 'X', width: 1, height: 1}
    @screen.placements << {image_id: '7', anchor_row: 0, anchor_col: 0,
                            cell_cols: 1, cell_rows: 1, x_off: 0, y_off: 0,
                            image: @state[:cache]['7']}
    Echoes::KittyGraphics.handle_chunk(@state, "a=d,d=A", '',
                                       screen: @screen, writer: @writer)
    assert_empty @screen.placements
    assert_empty @state[:cache]
  end

  test "a=d,d=i selects placements by i= (image id)" do
    @screen.placements << {image_id: '7', anchor_row: 0, anchor_col: 0,
                            cell_cols: 1, cell_rows: 1, x_off: 0, y_off: 0,
                            image: {rgba: 'X', width: 1, height: 1}}
    @screen.placements << {image_id: '8', anchor_row: 1, anchor_col: 0,
                            cell_cols: 1, cell_rows: 1, x_off: 0, y_off: 0,
                            image: {rgba: 'Y', width: 1, height: 1}}
    Echoes::KittyGraphics.handle_chunk(@state, "a=d,d=i,i=7", '',
                                       screen: @screen, writer: @writer)
    assert_equal ['8'], @screen.placements.map { |p| p[:image_id] }
  end

  test "X= / Y= sub-cell offsets propagate to the screen for fine alignment" do
    @state[:cache]['7'] = {rgba: 'X', width: 1, height: 1}
    Echoes::KittyGraphics.handle_chunk(@state, "a=p,i=7,X=3,Y=11", '',
                                       screen: @screen, writer: @writer)
    assert_equal 3,  @screen.images[0][:px_x_offset]
    assert_equal 11, @screen.images[0][:px_y_offset]
  end

  test "missing X= / Y= default to zero" do
    @state[:cache]['8'] = {rgba: 'X', width: 1, height: 1}
    Echoes::KittyGraphics.handle_chunk(@state, "a=p,i=8", '',
                                       screen: @screen, writer: @writer)
    assert_equal 0, @screen.images[0][:px_x_offset]
    assert_equal 0, @screen.images[0][:px_y_offset]
  end

  test "C=1 in display options propagates as suppress_cursor" do
    @state[:cache]['1'] = {rgba: 'X', width: 1, height: 1}
    Echoes::KittyGraphics.handle_chunk(@state, "a=p,i=1,C=1", '',
                                       screen: @screen, writer: @writer)
    assert_equal true, @screen.images[0][:suppress_cursor]
  end

  # --- helper: stub Screen + decode_image ---

  class StubScreen
    TINY_PNG_BYTES = "PNG-STUB".b

    attr_reader :images, :placements

    def initialize
      @images = []
      @placements = []
    end

    def cell_pixel_width;  8.0  end
    def cell_pixel_height; 16.0 end

    def respond_to?(meth, *)
      meth == :put_kitty_image || meth == :placements ||
        meth == :dispose_placements! || super
    end

    # Mirror Screen#dispose_placements! so the a=d / erase paths
    # behave the same against this stub. No animated-rep work
    # because there's no GUI wiring set up.
    def dispose_placements!(&filter)
      if filter
        @placements = @placements.reject(&filter)
      else
        @placements.clear
      end
    end

    def put_kitty_image(image: nil, rgba: nil, width: nil, height: nil,
                         cells_w:, cells_h:,
                         px_x_offset: 0, px_y_offset: 0,
                         suppress_cursor:, image_id: nil, z_index: 0)
      image ||= {rgba: rgba, width: width, height: height} if rgba
      @images << {rgba: image[:rgba], width: image[:width], height: image[:height],
                   image: image,
                   cells_w: cells_w, cells_h: cells_h,
                   px_x_offset: px_x_offset, px_y_offset: px_y_offset,
                   suppress_cursor: suppress_cursor,
                   image_id: image_id, z_index: z_index}
    end
  end
end

# Lightweight monkey-patch so dispatch tests can inject decoded
# images without going through the AppKit-backed PNG decoder.
# Uses TestHelpers.replace_singleton_method (test_helper.rb) so the swaps don't
# trip "method redefined" warnings — the helper removes the old
# entry before the new one lands.
module Echoes::KittyGraphics
  def self.stub_decoder(mapping)
    real = method(:decode_image)
    TestHelpers.replace_singleton_method(self, :decode_image) do |bytes, _format, _opts = {}, screen: nil|
      mapping[bytes]
    end
    yield
  ensure
    TestHelpers.replace_singleton_method(self, :decode_image) do |bytes, format, opts = {}, screen: nil|
      real.call(bytes, format, opts, screen: screen)
    end
  end

  # Like stub_decoder, but the replacement is a callable that
  # receives (bytes, format, opts, screen:). Useful for asserting
  # which branch the format dispatch took.
  def self.with_decoder(replacement)
    real = method(:decode_image)
    TestHelpers.replace_singleton_method(self, :decode_image, &replacement)
    yield
  ensure
    TestHelpers.replace_singleton_method(self, :decode_image) do |bytes, format, opts = {}, screen: nil|
      real.call(bytes, format, opts, screen: screen)
    end
  end
end

class Echoes::KittyGraphicsDecodeBombsTest < Test::Unit::TestCase
  def setup
    @state  = {chunks: {}, cache: {}}
    @screen = Echoes::KittyGraphicsTest::StubScreen.new
    @writes = []
    @writer = ->(s) { @writes << s }
  end

  test "an o=z payload that inflates past the cap is answered with EBADDATA" do
    bomb = Zlib::Deflate.deflate("\0".b * (Echoes::KittyGraphics::INFLATE_LIMIT_BYTES + 1024))
    t0 = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Echoes::KittyGraphics.handle_chunk(@state, "a=T,f=32,o=z,s=8192,v=8192,i=1",
                                        [bomb].pack('m0'), screen: @screen, writer: @writer)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - t0, :<, 2.0
    assert_empty @screen.images
    assert_includes @writes.first, 'EBADDATA'
  end

  test "an o=z payload within the cap still inflates" do
    rgba = ("\xFF\x00\x00\xFF" * 4).b
    Echoes::KittyGraphics.stub_decoder(rgba => {rgba: rgba, width: 2, height: 2}) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,f=100,o=z,i=2",
                                          [Zlib::Deflate.deflate(rgba)].pack('m0'),
                                          screen: @screen, writer: @writer)
    end
    assert_equal 1, @screen.images.size
    assert_includes @writes.first, 'OK'
  end

  test "a bitmap header claiming a gigantic image is refused before allocation" do
    require 'echoes/kitty_graphics_appkit'
    ok = Echoes::KittyGraphics::AppKitPng
    assert ok.dimensions_ok?(4096, 4096)
    refute ok.dimensions_ok?(40_000, 40_000)
    refute ok.dimensions_ok?(0, 10)
    refute ok.dimensions_ok?(10, -1)
  end

  # A 1x1 PNG, the smallest real image the decoder will take.
  ONE_PIXEL_PNG = "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAAAXNSR0IArs4c6QAAAHhlWElmTU0AKgAAAAgABAEaAAUAAAABAAAAPgEbAAUAAAABAAAARgEoAAMAAAABAAIAAIdpAAQAAAABAAAATgAAAAAAAATjAAAAAQAABOMAAAABAAOgAQADAAAAAQABAACgAgAEAAAAAQAAAAGgAwAEAAAAAQAAAAEAAAAAqmLrjwAAAAlwSFlzAADAZAAAwGQBJSP8gAAAAA1JREFUCB1jWKsqewEABDIBwOgwJ4MAAAAASUVORK5CYII=".unpack1(%q{m0})

  test "a decoded PNG carries the decoder's CGImage rather than an RGBA copy" do
    require 'echoes/kitty_graphics_appkit'
    image = Echoes::KittyGraphics::AppKitPng.decode(ONE_PIXEL_PNG)
    assert_equal [1, 1], [image[:width], image[:height]]
    assert_kind_of Fiddle::Pointer, image[:cg_image]
    refute image[:cg_image].null?
    assert_nil image[:rgba], 'no full-size pixel copy should be made'
    assert_equal 4, Echoes::KittyGraphics.image_bytes(image), 'the cache budget counts it by its dimensions'
  end
end

class Echoes::KittyGraphicsChunkingTest < Test::Unit::TestCase
  def setup
    @state  = {chunks: {}, cache: {}}
    @screen = Echoes::KittyGraphicsTest::StubScreen.new
    @writes = []
    @writer = ->(s) { @writes << s }
  end

  def b64(s) = [s].pack('m0')

  test "continuation chunks that carry only m= complete the transmission in flight" do
    Echoes::KittyGraphics.stub_decoder("ABCDEF" => {rgba: 'X', width: 1, height: 1}) do
      full = b64("ABCDEF")   # the client base64s the whole image, then slices the string
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,f=100,i=5,m=1", full[0, 3], screen: @screen, writer: @writer)
      Echoes::KittyGraphics.handle_chunk(@state, "m=1", full[3, 3], screen: @screen, writer: @writer)
      Echoes::KittyGraphics.handle_chunk(@state, "m=0", full[6..], screen: @screen, writer: @writer)
    end
    assert_equal 1, @screen.images.size
    assert_empty @state[:chunks]
    assert_includes @writes.last, 'i=5'
  end

  test "an oversized transmission is dropped rather than left wedged" do
    big = 'x' * (Echoes::KittyGraphics::CHUNK_LIMIT_BYTES - 10)
    Echoes::KittyGraphics.handle_chunk(@state, "a=T,f=100,i=6,m=1", big, screen: @screen, writer: @writer)
    Echoes::KittyGraphics.handle_chunk(@state, "m=1", 'y' * 100, screen: @screen, writer: @writer)
    assert_empty @state[:chunks]
    Echoes::KittyGraphics.stub_decoder("OK" => {rgba: 'X', width: 1, height: 1}) do
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,f=100,i=6", b64("OK"), screen: @screen, writer: @writer)
    end
    assert_equal 1, @screen.images.size
  end

  test "abandoned transmissions are capped" do
    10.times do |i|
      Echoes::KittyGraphics.handle_chunk(@state, "a=T,f=100,i=#{i + 1},m=1", b64("x"), screen: @screen, writer: @writer)
    end
    assert_operator @state[:chunks].size, :<=, Echoes::KittyGraphics::INFLIGHT_LIMIT
  end

  test "the image cache is bounded by decoded bytes" do
    budget = Echoes::KittyGraphics::CACHE_BUDGET_BYTES
    3.times do |i|
      Echoes::KittyGraphics.cache_image(@state, "big#{i}", {rgba: nil, width: 8192, height: 8192})  # 256 MB each
    end
    total = @state[:cache].sum { |_, img| Echoes::KittyGraphics.image_bytes(img) }
    assert_operator total, :<=, budget
    assert_equal ['big2'], @state[:cache].keys
  end
end

class Echoes::KittyGraphicsImageLifetimeTest < Test::Unit::TestCase
  def animated_image
    released = []
    img = {animated: true, rep: :rep, width: 2, height: 2, refs: 0, release: -> { released << :released }}
    [img, released]
  end

  test "an animated image is released when it leaves the cache with no placements" do
    img, released = animated_image
    state = {chunks: {}, cache: {}}
    Echoes::KittyGraphics.cache_image(state, '1', img)
    assert_empty released
    Echoes::KittyGraphics.clear_cache(state)
    assert_equal [:released], released
    assert_nil img[:rep]
  end

  test "an animated image still placed survives cache eviction and goes with its last placement" do
    img, released = animated_image
    state = {chunks: {}, cache: {}}
    Echoes::KittyGraphics.cache_image(state, '1', img)
    screen = Echoes::Screen.new(rows: 10, cols: 20)
    screen.cell_pixel_width = 8.0
    screen.cell_pixel_height = 16.0
    disposer = ->(pl) {
      i = pl[:image]
      i[:refs] -= 1
      Echoes::KittyGraphics.release_image_if_unreferenced(i)
    }
    screen.placement_disposer = disposer
    screen.put_kitty_image(image: img, image_id: '1', suppress_cursor: true)
    screen.cursor.col = 5
    screen.put_kitty_image(image: img, image_id: '1', suppress_cursor: true)
    assert_equal 2, img[:refs]
    Echoes::KittyGraphics.clear_cache(state)
    assert_empty released, "two placements still show it"
    screen.dispose_placements! { |pl| pl[:anchor_col] == 0 }
    assert_empty released, "one placement still shows it"
    screen.dispose_placements!
    assert_equal [:released], released
  end
end
