require 'json'
require 'yaml'

def assert(condition, message)
  abort message unless condition
end

def read_objects(dir, name)
  YAML.load_stream(File.read(File.join(dir, "#{name}.yaml"))).compact
end

def find(objects, kind, name = nil)
  objects.find do |object|
    object['kind'] == kind && (name.nil? || object.dig('metadata', 'name') == name)
  end || abort("Missing #{kind} #{name}")
end

def request(container)
  settings = container.fetch('resources').fetch('requests')
  cpu = settings.fetch('cpu').to_s
  memory = settings.fetch('memory')
  milli_cpu = cpu.end_with?('m') ? cpu.to_i : (cpu.to_f * 1000).round
  mem_mib = memory.end_with?('Gi') ? memory.to_i * 1024 : memory.to_i
  [milli_cpu, mem_mib]
end

def pod(deploy)
  deploy.dig('spec', 'template', 'spec')
end

def tf_values(dir, layer, env)
  JSON.parse(JSON.parse(File.read(File.join(dir, "#{layer}-#{env}.json"))))
end

dir = ARGV.fetch(0)
assert(find(read_objects(dir, 'istio-base'), 'CustomResourceDefinition', 'gateways.networking.istio.io'), 'missing Istio gateway CRD')

%w[dev prod].each do |env|
  prod = env == 'prod'
  cloud = read_objects(dir, "cloud-#{env}")
  edge = read_objects(dir, "edge-#{env}")
  control = find(cloud, 'Deployment', 'cdn-cloud-control')
  worker = find(cloud, 'Deployment', 'cdn-cloud-stats-worker')
  node = find(edge, 'Deployment', 'cdn-edge-edge')
  cache = pod(node).fetch('initContainers').first
  gateway = read_objects(dir, "gateway-#{env}")
  pilot = find(read_objects(dir, "istiod-#{env}"), 'Deployment', 'istiod')
  monitoring = read_objects(dir, "monitoring-#{env}")
  prom = find(monitoring, 'Prometheus')
  network = tf_values(dir, 'terraform', env)
  platform = tf_values(dir, 'platform', env)

  expected_zones = prod ? %w[ru-central1-a ru-central1-d ru-central1-f] : %w[ru-central1-d]
  assert(network['environment'] == env && network['zones'] == expected_zones && network['kubernetes'] == '1.35', "bad #{env} topology")
  assert(network['nodes'].values_at('per_zone', 'cores', 'memory') == (prod ? [2, 16, 64] : [1, 4, 16]), "wrong #{env} nodes")
  assert(network['postgres']['disk_gb'] == (prod ? 128 : 32), "wrong #{env} PostgreSQL storage")
  assert(network['kafka'].values_at('per_zone', 'disk_gb', 'partitions', 'replicas', 'min_insync') ==
         (prod ? [2, 5120, 96, 3, 2] : [1, 32, 3, 1, 1]), "wrong #{env} Kafka config")
  assert(network['clickhouse'].values_at('shards', 'disk_gb') == (prod ? [16, 8192] : [1, 32]), "wrong #{env} ClickHouse")
  assert(platform.values_at('environment', 'context', 'config', 'monitoring') ==
         [env, "highload-cdn-#{env}", "~/.kube/highload-cdn-#{env}", "monitoring-values-#{env}.yaml"], "wrong #{env} platform context")

  expected_gateway_replicas = prod ? 3 : 1
  service = find(gateway, 'Service', 'ingress-gateway')
  gateway_deploy = find(gateway, 'Deployment', 'ingress-gateway')
  assert(service.dig('spec', 'type') == 'LoadBalancer' &&
         service.dig('spec', 'externalTrafficPolicy') == 'Local' &&
         service.dig('spec', 'ports', 0).values_at('port', 'targetPort', 'nodePort') == [443, 8443, 30443] &&
         service.dig('spec', 'loadBalancerIP') == '192.0.2.40', "#{env} NLB wiring")
  assert(gateway_deploy.dig('spec', 'replicas') == expected_gateway_replicas, 'wrong gateway replica count')
  assert(pilot.dig('spec', 'replicas') == expected_gateway_replicas, 'wrong istiod replica count')
  assert([gateway_deploy, pilot].all? do |item|
    request(pod(item).fetch('containers').first) == (prod ? [300, 320] : [250, 256])
  end, 'wrong gateway/istiod requests')
  routes = find(cloud, 'VirtualService')
  assert(find(cloud, 'Gateway').dig('spec', 'servers', 0, 'tls', 'mode') == 'PASSTHROUGH', 'gateway terminates client TLS')
  assert(routes.dig('spec', 'tls', 0, 'route', 0, 'destination', 'host') == 'cdn-cloud-control.cdn.svc.cluster.local',
         'route and Service names differ')

  %w[prometheuses servicemonitors podmonitors prometheusrules].each do |crd|
    find(monitoring, 'CustomResourceDefinition', "#{crd}.monitoring.coreos.com")
  end
  operator = monitoring.find { |item| item['kind'] == 'Deployment' && item.dig('metadata', 'name').end_with?('-operator') }
  assert(operator, 'missing Prometheus Operator')
  assert(request(pod(operator).fetch('containers').first) == (prod ? [200, 512] : [100, 192]), 'wrong operator requests')
  assert(request(prom.fetch('spec')) == (prod ? [750, 3072] : [350, 768]), 'wrong Prometheus requests')
  assert(prom.dig('spec', 'replicas') == (prod ? 2 : 1), 'wrong Prometheus replicas')
  assert(prom.dig('spec', 'storage', 'volumeClaimTemplate', 'spec', 'resources', 'requests', 'storage') ==
         (prod ? '100Gi' : '10Gi'), 'wrong Prometheus PVC')
  assert(cache['name'] == 'edge-cache' && cache['restartPolicy'] == 'Always', 'cache is not a native sidecar')
  assert(control.dig('spec', 'template', 'metadata', 'annotations', 'sidecar.istio.io/nativeSidecar') == 'true', 'missing native Envoy annotation')
  assert([control, worker, node].all? do |item|
    app = pod(item).fetch('containers').first
    app['readinessProbe'] && app['lifecycle'] && app['startupProbe']
  end, 'missing application lifecycle or probes')

  if prod
    hpa = find(cloud, 'HorizontalPodAutoscaler')
    assert(hpa.fetch('spec').values_at('minReplicas', 'maxReplicas') == [6, 12], 'wrong HPA range')
    assert(hpa.dig('spec', 'metrics', 0, 'containerResource', 'target', 'averageUtilization') == 70, 'wrong CPU target')
    assert(hpa.dig('spec', 'metrics', 0, 'containerResource', 'container') == 'app', 'HPA includes proxy CPU')
    assert([control, worker].all? { |item| pod(item)['topologySpreadConstraints'].first['topologyKey'] == 'topology.kubernetes.io/zone' },
           'missing zone distribution')
    assert(worker.dig('spec', 'replicas') == 12 && node.dig('spec', 'replicas') == 4, 'wrong prod replicas')
    [control, worker, node].zip([cloud, cloud, edge]).each do |item, objects|
      find(objects, 'PodDisruptionBudget', item.dig('metadata', 'name'))
    end
    assert(request(pod(control).fetch('containers').first) == [1000, 768], 'wrong control requests')
    assert(request(pod(worker).fetch('containers').first) == [2000, 1024], 'wrong worker requests')
    assert(request(pod(node).fetch('containers').first) == [12000, 12288] && request(cache) == [4000, 8192], 'wrong PoP requests')
    assert(find(edge, 'Service', 'cdn-edge-edge').dig('spec', 'ports').map { |port| port.values_at('protocol', 'nodePort') } ==
           [['TCP', 30444], ['UDP', 30445]], 'wrong edge entry ports')
    assert([4 * 120, 8 * 50, 3 * 10_000].zip([385.3, 260, 25_000]).all? { |supply, demand| supply >= demand },
           'insufficient ready replica capacity after failure')
    cloud_apps = [[13 * 1100, 13 * 896], [12 * 2100, 12 * 1152]]
    reservations = cloud_apps + [[4000, 10_240]]
    assert(reservations.transpose.map(&:sum) == [43_500, 35_712], 'prod requests do not match report')
    assert([12_550, 11_584].zip([14_000, 48 * 1024]).all? { |used, available| used < available },
           'largest post-failure node assignment does not fit')
  else
    assert([control, worker, node].all? { |item| item.dig('spec', 'replicas') == 1 }, 'dev should have one replica per Deployment')
    assert((cloud + edge).none? { |item| %w[HorizontalPodAutoscaler PodDisruptionBudget].include?(item['kind']) }, 'dev should not have HPA or PDB')
    requests = [control, worker, node].map { |item| request(pod(item).fetch('containers').first) } + [request(cache), [200, 256]]
    assert(requests.transpose.map(&:sum) == [1450, 1920], 'dev application requests do not match report')
  end
  puts "#{env}: topology, routing, requests, storage and lifecycle OK"
end

dr = read_objects(dir, 'cloud-dr')
assert(find(dr, 'Deployment', 'cdn-cloud-control').dig('spec', 'replicas') == 2, 'missing warm DR replicas')
assert(dr.none? { |item| item['kind'] == 'Deployment' && item.dig('metadata', 'name') == 'cdn-cloud-stats-worker' },
       'DR depends on the cloud statistics worker')
puts 'DR: control only'

state = Dir['infra/{terraform,platform}/envs/*.backend.hcl'].map do |path|
  contents = File.read(path)
  assert(contents.match?(/^use_lockfile\s*=\s*true$/), "no lock in #{path}")
  contents[/^key\s*=\s*"([^"]+)"/, 1]
end
assert(state.compact.uniq.size == 4, 'expected four distinct remote state keys')
