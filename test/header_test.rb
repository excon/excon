# frozen_string_literal: true

require_relative 'test_helper'

class HeaderTest < Minitest::Test
  def setup
    @headers = Excon::Headers.new
    @headers['Exact-Case'] = 'expected'
    @headers['Another-Fixture'] = 'another'
  end

  def test_stores_and_retrieves_as_received
    assert_equal 'expected', @headers['Exact-Case']
  end

  def test_enumerates_keys_as_received
    assert_includes @headers.keys, 'Exact-Case'
    assert_includes @headers.keys, 'Another-Fixture'
  end

  def test_reads_case_insensitively
    assert_equal 'expected', @headers['EXACT-CASE']
  end

  def test_reads_nil_for_missing_key
    assert_nil @headers['Missing-Header']
  end

  def test_assoc_is_case_insensitive
    # returns the downcased key
    assert_equal %w[exact-case expected], @headers.assoc('exact-Case')
  end

  def test_assoc_accepts_a_symbol_key
    # like #[], #fetch and #key?, which all read Symbol header names
    assert_equal %w[exact-case expected], @headers.assoc(:'Exact-Case')
    assert_nil @headers.assoc(:'Missing-Header')
  end

  def test_delete_is_case_insensitive
    @headers['Extra'] = 'yes'

    assert_equal 'yes', @headers.delete('extra')
  end

  def test_delete_removes_key_as_received
    @headers['Extra'] = 'yes'
    @headers.delete('extra')

    refute @headers.key?('Extra')
    assert_equal %w[Exact-Case Another-Fixture], @headers.keys
  end

  def test_delete_removes_every_spelling
    @headers['Extra'] = 'a'
    @headers['extra'] = 'b'
    @headers.delete('EXTRA')

    assert_equal %w[Exact-Case Another-Fixture], @headers.keys
  end

  def test_delete_compares_like_the_other_lookups
    @headers['ß'] = '1'
    @headers.delete('SS')

    assert_equal '1', @headers['ß']
    assert_includes @headers.keys, 'ß'
  end

  def test_delete_missing_key_calls_block
    assert_equal 'called with notpresent', @headers.delete('notpresent') { |key| "called with #{key}" }
  end

  def test_fetch_is_case_insensitive
    assert_equal 'expected', @headers.fetch('exact-CASE')
  end

  def test_fetch_missing_key_returns_default
    assert_equal 'default', @headers.fetch('missing', 'default')
  end

  def test_fetch_missing_key_calls_block
    assert_equal 'got missing', @headers.fetch('missing') { |key| "got #{key}" }
  end

  def test_fetch_missing_key_without_default_warns
    error = assert_raises(Excon::Error::Warning) { @headers.fetch('Missing-Header') }
    assert_match(/"Missing-Header".*KeyError/, error.message)
  end

  def test_fetch_missing_key_without_default_returns_nil
    silence_warnings { assert_nil @headers.fetch('Missing-Header') }
  end

  def test_fetch_missing_key_with_nil_default_does_not_warn
    assert_nil @headers.fetch('Missing-Header', nil)
  end

  def test_fetch_block_gets_the_key_as_given
    assert_equal 'got Missing-Header', @headers.fetch('Missing-Header') { |key| "got #{key}" }
  end

  def test_has_key_is_case_insensitive
    assert @headers.key?('EXACT-case')
    refute @headers.key?('missing')
  end

  def test_values_at_is_case_insensitive
    assert_equal %w[expected another], @headers.values_at('exACT-cASE', 'anotheR-fixturE')
  end

  def test_values_at_returns_nil_for_missing_keys
    assert_equal ['expected', nil], @headers.values_at('exact-case', 'missing-header')
  end

  def test_changes_to_copy_leave_original_alone
    copy = @headers.dup
    copy['Extra'] = 'yes'
    copy.delete('Exact-Case')

    assert_nil @headers['Extra']
    assert_equal 'expected', @headers['Exact-Case']
  end

  def test_merge_leaves_original_alone
    merged = @headers.merge('Extra' => 'yes')

    assert_equal 'yes', merged['extra']
    assert_nil @headers['extra']
    refute @headers.key?('Extra')
  end

  def test_clear_removes_case_insensitive_lookups
    @headers.clear
    assert_nil @headers['exact-case']
    assert_nil @headers['another-fixture']
    refute @headers.key?('exact-case')
    assert_empty @headers
    assert_equal({}, @headers.to_h)
  end

  def test_delete_if_removes_case_insensitive_lookups
    @headers.delete_if { |key, _value| key == 'Exact-Case' }
    assert_nil @headers['exact-case']
    assert_equal 'another', @headers['another-fixture']
    refute @headers.key?('exact-case')
    assert_equal 1, @headers.size
    assert @headers.key?('another-fixture')
  end

  def test_keep_if_removes_case_insensitive_lookups
    @headers.keep_if { |key, _value| key == 'Exact-Case' }
    assert_equal 'expected', @headers['exact-case']
    assert_nil @headers['another-fixture']
    refute @headers.key?('another-fixture')
    assert_equal 1, @headers.size
    assert @headers.key?('exact-case')
  end

  def test_reject_bang_removes_case_insensitive_lookups
    assert_equal @headers, @headers.reject! { |key, _value| key == 'Exact-Case' }
    assert_nil @headers.reject! { false }
    assert_nil @headers['exact-case']
    assert_equal 'another', @headers['another-fixture']
    refute @headers.key?('exact-case')
  end

  def test_select_bang_removes_case_insensitive_lookups
    assert_equal @headers, @headers.select! { |key, _value| key == 'Exact-Case' }
    assert_nil @headers.select! { true }
    assert_equal 'expected', @headers['exact-case']
    assert_nil @headers['another-fixture']
    refute @headers.key?('another-fixture')
  end

  def test_shift_removes_case_insensitive_lookups
    assert_equal ['Exact-Case', 'expected'], @headers.shift
    assert_nil @headers['exact-case']
    assert_equal 'another', @headers['another-fixture']
    refute @headers.key?('exact-case')
    assert_equal 1, @headers.size
  end

  def test_replace_removes_case_insensitive_lookups
    @headers.replace('New-Header' => 'new')
    assert_nil @headers['exact-case']
    assert_equal 'new', @headers['new-header']
    refute @headers.key?('another-fixture')
    assert_equal 1, @headers.size
    assert_equal({ 'New-Header' => 'new' }, @headers.to_h)
  end

  def test_transform_values_bang_updates_case_insensitive_lookups
    assert_equal @headers, @headers.transform_values!(&:upcase)
    assert_equal 'EXPECTED', @headers['exact-case']
    assert_equal 'ANOTHER', @headers['another-fixture']
    assert_equal 2, @headers.size
    assert_equal 'EXPECTED', @headers['EXACT-CASE']
  end

  def test_transform_keys_bang_updates_case_insensitive_lookups
    assert_equal @headers, @headers.transform_keys!(&:downcase)
    assert_equal 'expected', @headers['EXACT-CASE']
    assert_equal 'another', @headers['ANOTHER-FIXTURE']
    assert @headers.key?('exact-case')
    assert_equal 2, @headers.size
  end

  def test_compact_bang_removes_case_insensitive_lookups
    @headers['Nil-Header'] = nil
    assert_equal @headers, @headers.compact!
    assert_nil @headers['nil-header']
    refute @headers.key?('nil-header')
    assert_equal 'expected', @headers['exact-case']
    assert_equal 2, @headers.size
  end

  def test_update_adds_case_insensitive_lookups
    assert_equal @headers, @headers.update('Exact-Case' => 'updated', 'New-Header' => 'new')
    assert_equal 'updated', @headers['exact-case']
    assert_equal 'new', @headers['new-header']
    assert_equal 'another', @headers['another-fixture']
  end

  def test_include_is_case_insensitive
    assert_includes @headers, 'exact-case'
    refute_includes @headers, 'missing-header'
  end

  def test_dig_is_case_insensitive
    @headers['Nested'] = { 'a' => ['b'] }

    assert_equal 'expected', @headers.dig('exact-case')
    assert_equal 'b', @headers.dig('nested', 'a', 0)
    assert_nil @headers.dig('missing-header', 'a')
  end

  def test_dig_into_a_string_raises_type_error
    assert_raises(TypeError) { @headers.dig('exact-case', 'a') }
  end

  def test_fetch_values_is_case_insensitive
    assert_equal %w[another expected], @headers.fetch_values('another-fixture', 'exact-case')
  end

  def test_fetch_values_missing_key_raises_key_error
    error = assert_raises(KeyError) { @headers.fetch_values('exact-case', 'Missing-Header') }
    assert_equal 'Missing-Header', error.key
  end

  def test_fetch_values_missing_key_calls_block
    values = @headers.fetch_values('exact-case', 'Missing-Header') { |key| "called with #{key}" }
    assert_equal ['expected', 'called with Missing-Header'], values
  end

  def test_slice_is_case_insensitive
    assert_equal({ 'Exact-Case' => 'expected' }, @headers.slice('exact-case', 'missing-header'))
  end

  def test_slice_keeps_the_requested_order
    assert_equal %w[Another-Fixture Exact-Case], @headers.slice('another-fixture', 'exact-case').keys
  end

  def test_assignment_keeps_the_first_spelling_and_position
    @headers['exact-case'] = 'other'
    @headers['Exact-Case'] = 'last'

    assert_equal %w[Exact-Case Another-Fixture], @headers.keys
    assert_equal({ 'Exact-Case' => 'last' }, @headers.slice('EXACT-CASE'))
    assert_equal 'last', @headers['exact-case']
  end

  # raw_delete skips the downcased copy, so the name is known but not stored
  def test_assignment_after_raw_delete_uses_the_given_key
    @headers.raw_delete('Exact-Case')
    @headers['exact-case'] = 'new'

    assert_equal({ 'Another-Fixture' => 'another', 'exact-case' => 'new' }, @headers.to_h)
  end

  def test_store_matches_a_symbol_even_when_the_value_is_nil
    headers = Excon::Headers[Host: nil]
    headers.store('host', 'example.org')

    assert_equal({ Host: 'example.org' }, headers.to_h)
    assert_equal 'example.org', headers.delete('HOST')
    assert_empty headers
  end

  def test_merge_combines_different_spellings_in_order
    merged = @headers.merge('exact-case' => 'second', 'EXACT-CASE' => 'third') do |_key, old, new_value|
      [old, new_value].join(', ')
    end

    assert_equal 'expected, second, third', merged.fetch('Exact-Case')
    assert_equal @headers.keys, merged.keys
    assert_equal 'expected', @headers['exact-case']
  end

  def test_merge_bang_and_update_do_not_add_another_spelling
    assert_same @headers, @headers.merge!('exact-case' => 'second')
    assert_same @headers, @headers.update('EXACT-CASE' => 'third')
    assert_equal %w[Exact-Case Another-Fixture], @headers.keys
    assert_equal 'third', @headers['exact-case']
  end

  def test_replace_collapses_different_spellings
    @headers.replace('New' => 'first', 'Other' => 'other', 'new' => 'last')

    assert_equal %w[New Other], @headers.keys
    assert_equal %w[last other], @headers.values_at('NEW', 'other')
  end

  def test_transform_keys_bang_collapses_different_spellings_in_order
    @headers['Third'] = 'last'
    @headers.transform_keys!('Another-Fixture' => 'exact-case', 'Third' => 'Exact-Case')

    assert_equal({ 'Exact-Case' => 'last' }, @headers.to_h)
    assert_equal 'last', @headers['EXACT-CASE']
  end

  def test_bracket_constructor_applies_repeated_keys_in_order
    pairs = [['Aa', 1], ['aa', 2], ['Aa', 3]]

    assert_equal({ 'Aa' => 3 }, Excon::Headers[pairs])
    assert_equal({ 'Aa' => 3 }, Excon::Headers[*pairs.flatten])
  end

  def test_except_is_case_insensitive
    assert_equal({ 'Another-Fixture' => 'another' }, @headers.except('exact-case', 'missing-header'))
  end

  def test_bracket_constructor_builds_case_insensitive_lookups
    headers = Excon::Headers['Exact-Case', 'expected', 'Another-Fixture', 'another']
    assert_equal 'expected', headers['exact-case']
    assert_equal 'another', headers['another-fixture']
    assert headers.key?('exact-case')
    assert_equal 'expected', Excon::Headers['Exact-Case' => 'expected']['exact-case']
  end

  def test_transform_keys_bang_accepts_a_hash
    @headers.transform_keys!({ 'Exact-Case' => 'Renamed' })

    assert_equal 'expected', @headers['renamed']
    assert_nil @headers['exact-case']
    assert_equal 'another', @headers['another-fixture']
  end

  def test_break_from_block_keeps_lookups_in_sync
    @headers.delete_if do |key, _value|
      break if key == 'Another-Fixture'

      true
    end

    assert_equal %w[Another-Fixture], @headers.keys
    assert_nil @headers['exact-case']
  end

  def test_raise_from_block_keeps_lookups_in_sync
    assert_raises(RuntimeError) do
      @headers.transform_values! { |value| value == 'another' ? raise('stop') : value.upcase }
    end

    assert_equal 'EXPECTED', @headers.to_h['Exact-Case']
    assert_equal 'EXPECTED', @headers['exact-case']
  end

  def test_update_accepts_objects_that_convert_to_hash
    convertible = Object.new
    def convertible.to_hash
      { 'New-Header' => 'new' }
    end
    @headers.update(convertible)

    assert_equal 'new', @headers['new-header']
  end
end

# response_header.ru answers GET /foo with MixedCase-Header: MixedCase,
# UPPERCASE-HEADER: UPPERCASE and lowercase-header: lowercase. It's used as a
# proxy, so the request for foo.com reaches it whatever the host.
class HeaderResponseTest < Minitest::Test
  include TestServer
  include WithoutProxyEnv

  test_server :webrick, 'response_header.ru'

  def test_get_header_whatever_the_server_capitalization
    response = request_foo

    assert_equal 'MixedCase', response.get_header('mixedcase-header')
    assert_equal 'UPPERCASE', response.get_header('uppercase-header')
    assert_equal 'lowercase', response.get_header('lowercase-header')
  end

  def test_get_header_whatever_the_key_capitalization
    response = request_foo

    assert_equal 'MixedCase', response.get_header('MIXEDCASE-HEADER')
    assert_equal 'MixedCase', response.get_header('MiXeDcAsE-hEaDeR')
  end

  def test_get_header_returns_nil_for_missing_header
    assert_nil request_foo.get_header('missing')
  end

  private

  def request_foo
    connection = Excon.new('http://foo.com:8080', proxy: 'http://127.0.0.1:9292')
    connection.request(method: :get, path: '/foo')
  end
end
