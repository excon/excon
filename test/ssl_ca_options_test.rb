# frozen_string_literal: true

require_relative 'test_helper'
require 'tmpdir'

# :ssl_ca_file, :ssl_ca_path and :ssl_cert_store replace the default CAs
# (OpenSSL's default paths, SSL_CERT_FILE and SSL_CERT_DIR) rather than adding
# to them.
#
# test/fixtures/rackups/ssl.ru serves the self-signed 127.0.0.1.cert.crt on
# 127.0.0.1:9443. SSL_CERT_FILE and SSL_CERT_DIR also set OpenSSL's default
# paths, so pointing either at that certificate makes it a default CA. The
# unrelated, also self-signed, excon.cert.crt stands in for a private CA that
# didn't sign the server's certificate.
class SslCaOptionsTest < Minitest::Test
  include TestServer
  include WithoutProxyEnv

  CA_ENV_KEYS = %w[SSL_CERT_FILE SSL_CERT_DIR].freeze

  test_server :webrick, 'ssl.ru'

  def setup
    super
    @saved_ca_env = CA_ENV_KEYS.to_h { |key| [key, ENV.delete(key)] }
    @server_ca = data_path('127.0.0.1.cert.crt')
    @other_ca = data_path('excon.cert.crt')
    @ca_dirs = []
  end

  def teardown
    @saved_ca_env&.each { |key, value| ENV[key] = value }
    @ca_dirs&.each { |dir| FileUtils.remove_entry(dir) }
    super
  end

  def test_ssl_cert_file_is_trusted_without_a_ca_option
    ENV['SSL_CERT_FILE'] = @server_ca

    assert_trusted
  end

  def test_ssl_cert_dir_is_trusted_without_a_ca_option
    ENV['SSL_CERT_DIR'] = ca_dir(@server_ca)

    assert_trusted
  end

  def test_ca_path_is_trusted
    assert_trusted(ssl_ca_path: ca_dir(@server_ca))
  end

  def test_ca_file_replaces_ssl_cert_file
    ENV['SSL_CERT_FILE'] = @server_ca

    refute_trusted(ssl_ca_file: @other_ca)
  end

  def test_ca_file_replaces_ssl_cert_dir
    ENV['SSL_CERT_DIR'] = ca_dir(@server_ca)

    refute_trusted(ssl_ca_file: @other_ca)
  end

  def test_ca_path_replaces_ssl_cert_file
    ENV['SSL_CERT_FILE'] = @server_ca

    refute_trusted(ssl_ca_path: ca_dir(@other_ca))
  end

  def test_ca_path_replaces_ssl_cert_dir
    ENV['SSL_CERT_DIR'] = ca_dir(@server_ca)

    refute_trusted(ssl_ca_path: ca_dir(@other_ca))
  end

  def test_cert_store_replaces_ssl_cert_file
    ENV['SSL_CERT_FILE'] = @server_ca

    refute_trusted(ssl_cert_store: cert_store(@other_ca))
  end

  def test_cert_store_replaces_ssl_cert_dir
    ENV['SSL_CERT_DIR'] = ca_dir(@server_ca)

    refute_trusted(ssl_cert_store: cert_store(@other_ca))
  end

  def test_default_cas_are_not_added_to_the_callers_cert_store
    ENV['SSL_CERT_FILE'] = @server_ca
    store = cert_store(@other_ca)

    # whether the request succeeds is covered above
    begin
      get(ssl_cert_store: store)
    rescue Excon::Error::Certificate
      nil
    end

    refute store.verify(OpenSSL::X509::Certificate.new(File.read(@server_ca)))
  end

  # the README's way to trust a private CA as well as the defaults
  def test_cert_store_with_default_paths_trusts_the_default_cas
    ENV['SSL_CERT_FILE'] = @server_ca
    store = OpenSSL::X509::Store.new
    store.set_default_paths
    store.add_file(@other_ca)

    assert_trusted(ssl_cert_store: store)
  end

  private

  def get(options)
    Excon.get('https://127.0.0.1:9443/content-length/100', ssl_verify_peer: true, **options)
  end

  def assert_trusted(options = {})
    assert_equal 200, get(options).status
  end

  def refute_trusted(options)
    error = assert_raises(Excon::Error::Certificate) { get(options) }

    assert_match(/certificate verify failed/, error.message)
  end

  def cert_store(file)
    OpenSSL::X509::Store.new.tap { |store| store.add_file(file) }
  end

  # OpenSSL looks up CAs in a directory by file name: the hash of the subject
  def ca_dir(file)
    dir = Dir.mktmpdir
    @ca_dirs << dir
    hash = OpenSSL::X509::Certificate.new(File.read(file)).subject.hash
    FileUtils.cp(file, File.join(dir, format('%08x.0', hash)))
    dir
  end
end
