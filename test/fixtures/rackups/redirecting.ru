require 'json'

app = lambda do |env|
  request = Rack::Request.new(env)

  case [request.request_method, request.path_info]
  in ['POST', '/first']
    [303, { 'location' => "#{request.base_url}/second" }, []]
  in ['GET', '/moved']
    [302, { 'location' => "#{request.base_url}/second" }, ['moved']]
  in ['GET', '/no_location']
    [302, {}, ['no location']]
  in ['GET', '/to_unix']
    [302, { 'location' => 'unix:///second' }, ['to unix']]
  in ['GET' | 'HEAD', '/second']
    post_body = request.body.read
    if post_body == '' && env['CONTENT_LENGTH'].nil? && env['HTTP_TRANSFER_ENCODING'].nil?
      [200, { 'content-type' => 'text/plain' }, ['ok']]
    else
      [200, { 'content-type' => 'application/json' }, [JSON.pretty_generate(env)]]
    end
  in ['POST', '/307' | '/308']
    request.body.read
    [request.path_info[1..].to_i, { 'location' => "#{request.base_url}/echo" }, ['resend']]
  in ['POST', '/echo']
    [200, { 'content-type' => 'text/plain' }, [request.body.read]]
  else
    [404, { 'content-type' => 'text/plain' }, ['Not Found']]
  end
end

run app
