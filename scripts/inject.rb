require_relative 'manifests'

dir, env = ARGV
configs = read_objects(dir, "istiod-#{env}")
mesh = find(configs, 'ConfigMap', 'istio')['data']['mesh']
injector = find(configs, 'ConfigMap', 'istio-sidecar-injector')['data']
{'mesh' => mesh, 'template' => injector['config'], 'values' => injector['values']}.each do |name, value|
  File.write(File.join(dir, name), value)
end
%w[cloud gateway].each do |chart|
  name = "#{chart}-#{env}"
  # Explicit revision prevents istioctl from querying a live webhook.
  ok = system('istioctl', 'kube-inject', '--revision', 'default',
              '--injectConfigFile', File.join(dir, 'template'), '--meshConfigFile', File.join(dir, 'mesh'),
              '--valuesFile', File.join(dir, 'values'), '-f', File.join(dir, "#{name}.yaml"),
              '-o', File.join(dir, "injected-#{name}.yaml"))
  assert(ok, "failed to inject #{name}")
end
read_objects(dir, "injected-cloud-#{env}").select { |o| o['kind'] == 'Deployment' }.each do |d|
  proxy = pod(d).fetch('initContainers').find { |c| c['name'] == 'istio-proxy' }
  assert(proxy && proxy['restartPolicy'] == 'Always', 'missing native proxy')
  config = proxy['env'].find { |v| v['name'] == 'ISTIO_PROMETHEUS_ANNOTATIONS' }
  assert(config && JSON.parse(config['value']) == {'scrape' => 'true', 'port' => '8081', 'path' => '/metrics'}, 'missing merged metrics')
  assert(d.dig('spec', 'template', 'metadata', 'annotations', 'prometheus.io/port') == '15020', 'wrong agent port')
end
