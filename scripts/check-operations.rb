require_relative 'manifests'

dir = ARGV.fetch(0)
def manifests(path)
  Dir["#{path}/*.yaml"].flat_map { |file| YAML.load_stream(File.read(file)).compact }
end

def match_labels?(labels, selector)
  selector.fetch('matchLabels', {}).all? { |key, value| labels[key] == value } &&
    selector.fetch('matchExpressions', []).all? do |item|
      item['operator'] == 'In' && item['values'].include?(labels[item['key']])
    end
end

def check_routes(cloud, edge, gateway)
  ingress = find(cloud, 'Gateway')['spec']
  assert(match_labels?(gateway.dig('spec', 'template', 'metadata', 'labels'), 'matchLabels' => ingress['selector']), 'gateway selector')
  assert(ingress['servers'].map { |s| s.dig('tls', 'mode') } == %w[SIMPLE MUTUAL], 'wrong TLS modes')
  assert(find(cloud, 'PeerAuthentication')['spec'] == {'mtls' => {'mode' => 'STRICT'}}, 'incomplete mTLS')
  assert(find(cloud, 'DestinationRule').dig('spec', 'trafficPolicy', 'tls', 'mode') == 'ISTIO_MUTUAL', 'missing mesh TLS')
  assert(find(cloud, 'AuthorizationPolicy').dig('spec', 'rules', 0, 'from', 0, 'source', 'principals') ==
         ["cluster.local/ns/istio-ingress/sa/#{pod(gateway)['serviceAccountName']}"], 'control must trust only the gateway')
  public_api, sync = %w[cdn-cloud-control cdn-cloud-control-sync].each_with_index.map do |name, i|
    vs = find(cloud, 'VirtualService', name)['spec']
    assert(ingress['servers'][i]['hosts'] == ["cdn/#{vs['hosts'].first}"] && vs['gateways'] == ['cdn-cloud-control'], 'wrong SNI')
    vs['http'].each do |route|
      dest = route.dig('route', 0, 'destination')
      assert(dest == {'host' => 'cdn-cloud-control.cdn.svc.cluster.local', 'port' => {'number' => 8080}}, 'wrong control endpoint')
    end
    vs
  end
  paths = YAML.load_file('api/control.openapi.yaml').fetch('paths')
  expected = %w[250ms 350ms 350ms 350ms 1s 350ms 350ms]
  assert(public_api['http'].map { |r| r['timeout'] } == expected, 'public API deadlines')
  paths.each do |path, methods|
    next if path.start_with?('/internal/')
    methods.each do |method, op|
      next if method == 'parameters'
      matches = public_api['http'].select do |route|
        m = route['match'].first
        m['method']['exact'] == method.upcase && /\A#{m.dig('uri', 'regex')}\z/.match?(path)
      end
      route = matches.first
      assert(matches.size == 1 && route['name'].delete('-') == op['operationId'].downcase &&
             route.dig('retries', 'attempts') == 0 && route.dig('headers', 'request', 'remove') == ['x-edge-identity'], path)
    end
  end
  distant, near = sync['http']
  assert(distant.dig('match', 0, 'headers', 'x-cdn-link', 'exact') == 'distant' && distant['retries'] == {'attempts' => 0}, 'distant retry')
  assert(near['retries'] == {'attempts' => 1, 'perTryTimeout' => '120ms', 'retryOn' => 'connect-failure,reset,503,504', 'backoff' => '10ms'}, 'near retry')
  sync['http'].each do |r|
    assert(r['timeout'] == '250ms' && r.dig('headers', 'request', 'set', 'x-edge-identity') == '%DOWNSTREAM_PEER_URI_SAN%', 'identity or sync timeout')
  end
  vars = pod(find(edge, 'Deployment'))['containers'].first['env'].map { |v| v.values_at('name', 'value') }.to_h
  assert(vars['CDN_SYNC_RETRIES'] == '0' && vars['CDN_SYNC_URL'] == "https://#{sync['hosts'].first}/internal/v1/edge-sync", 'edge sync')
end

def check_scrapes(prom, workloads, monitors)
  workloads.each do |deployment, namespace, ports|
    labels = deployment.dig('spec', 'template', 'metadata', 'labels')
    matched = monitors.select do |m|
      ns = m.dig('spec', 'namespaceSelector', 'matchNames') || ['cdn-edge']
      ns.include?(namespace) && match_labels?(labels, m.dig('spec', 'selector'))
    end
    assert(matched.size == 1, "missing or duplicate monitor for #{labels}")
    monitor = matched.first
    assert(match_labels?(monitor.dig('metadata', 'labels'), prom['podMonitorSelector']), 'invisible PodMonitor')
    containers = pod(deployment).fetch('containers') + pod(deployment).fetch('initContainers', [])
    exposed = containers.flat_map { |c| c.fetch('ports', []) }.map { |p| p.values_at('name', 'containerPort') }.to_h
    actual = monitor.dig('spec', 'podMetricsEndpoints').map do |endpoint|
      assert(endpoint['interval'] == '15s', 'wrong interval')
      [exposed.fetch(endpoint['port']), endpoint['path']]
    end
    assert(actual == ports, "wrong scrape target #{actual}")
  end
end

argo = manifests('deploy/argocd')
rules = manifests('monitoring/rules')
scrape = manifests('monitoring/scrape')
pop = manifests('monitoring/scrape/edge')
telemetry = manifests('monitoring/gateway')
apps = argo.select { |obj| obj['kind'] == 'Application' } + read_objects(dir, 'sites')
assert(apps.size == 27, 'incomplete delivery')
revisions = []
%w[dev prod].each do |env|
  cloud = read_objects(dir, "cloud-#{env}")
  edge = read_objects(dir, "edge-#{env}")
  gateway = find(read_objects(dir, "injected-gateway-#{env}"), 'Deployment')
  prom = find(read_objects(dir, "monitoring-#{env}"), 'Prometheus')['spec']
  check_routes(cloud, edge, gateway)
  workloads = [[gateway, 'istio-ingress', [[15090, '/stats/prometheus']]],
               [find(edge, 'Deployment'), 'cdn-edge', [[8081, '/metrics'], [8082, '/metrics']]]]
  cloud.select { |o| o['kind'] == 'Deployment' }.each do |deployment|
    annotations = deployment.dig('spec', 'template', 'metadata', 'annotations')
    assert(annotations['prometheus.io/port'] == '8081' && annotations['prometheus.io/path'] == '/metrics', 'bad merge')
    workloads << [deployment, 'cdn', [[15020, '/stats/prometheus']]]
  end
  if env == 'prod'
    local_prom = find(read_objects(dir, 'monitoring-pop'), 'Prometheus')['spec']
    assert(local_prom.dig('podMonitorNamespaceSelector', 'matchLabels', 'kubernetes.io/metadata.name') == 'cdn-edge', 'PoP monitor scope')
    check_scrapes(local_prom, [workloads.delete_at(1)], pop)
    check_scrapes(prom, workloads, scrape)
  else
    check_scrapes(prom, workloads, scrape + pop)
  end
  assert(rules.all? { |r| match_labels?(r.dig('metadata', 'labels'), prom['ruleSelector']) }, 'invisible rules')
  assert(prom.dig('alerting', 'alertmanagers', 0, 'name') == 'alertmanager', 'missing Alertmanager')
  if env == 'prod'
    assert(prom.values_at('retention', 'retentionSize') == %w[35d 250GB], 'retention')
    assert(!find(cloud, 'Deployment', 'cdn-cloud-control')['spec'].key?('replicas'), 'HPA conflict')
  end
  sources = {'deploy/cloud' => cloud, 'deploy/edge' => edge, 'monitoring/gateway' => telemetry,
             'monitoring/rules' => rules, 'monitoring/scrape' => scrape, 'monitoring/scrape/edge' => pop}
  delivered = []
  apps.each do |app|
    spec = app['spec']
    project = find(argo, 'AppProject', spec['project'])['spec']
    next unless (spec['destination']['server'].include?('://dev.') ? 'dev' : 'prod') == env
    assert(project['destinations'].include?(spec['destination']) && project['clusterResourceWhitelist'] == [], 'destination')
    kinds = spec['sources'].flat_map do |source|
      path = source['path']
      delivered << path
      assert(project['sourceRepos'] == [source['repoURL']], 'unexpected Git source')
      revisions << source['targetRevision'] if env == 'prod'
      if source['helm']
        assert(source['helm']['valueFiles'] == ["values-#{env}.yaml"] && source['helm']['releaseName'] == "cdn-#{File.basename(path)}", 'chart values')
      end
      sources.fetch(path).map do |obj|
        group = obj['apiVersion'].include?('/') ? obj['apiVersion'].split('/').first : ''
        {'group' => group, 'kind' => obj['kind']}
      end
    end
    allowed = project['namespaceResourceWhitelist']
    assert((kinds - allowed).empty? && (allowed - kinds).empty?, "permissions in #{spec['project']}")
    next unless spec['project'] == 'cdn-cloud-prod'
    assert(spec.dig('ignoreDifferences', 0, 'jsonPointers') == ['/spec/replicas'] &&
           spec.dig('syncPolicy', 'syncOptions').include?('RespectIgnoreDifferences=true'), 'HPA sync')
  end
  assert(delivered.uniq.sort == sources.keys.sort, "missing #{env} source")
  puts "#{env}: API contracts, mTLS, discovery and Argo CD permissions OK"
end
assert(revisions.uniq.size == 1 && revisions.first.match?(/\A[0-9a-f]{40}\z/), 'prod must use one Git commit')
groups = rules.flat_map { |rule| rule.fetch('spec').fetch('groups') }
File.write(File.join(dir, 'rules.yaml'), YAML.dump('groups' => groups))

# Exercise the exact month selector with sparse data from two adjacent months.
monthly = groups.flat_map { |g| g['rules'] }.find { |r| r['record'] == 'cdn:api:requests_month' }
test = {'interval' => '1m', 'input_series' => [
  {'series' => 'cdn:month{month="1"}', 'values' => '1 stale'},
  {'series' => 'cdn:month{month="2"}', 'values' => '_ 1'},
  {'series' => 'cdn:api:requests_minute{month="1"}', 'values' => '60 stale'},
  {'series' => 'cdn:api:requests_minute{month="2"}', 'values' => '_ 120'}
], 'promql_expr_test' => [
  {'expr' => monthly.fetch('expr'), 'eval_time' => '1m',
   'exp_samples' => [{'labels' => '{month="2"}', 'value' => 120}]}
]}
clock = groups.flat_map { |g| g['rules'] }.find { |r| r['record'] == 'cdn:month' }
# promtool starts at 1970-01-01 UTC. February begins at 21:00 UTC on Jan 31.
midnight = (31 * 24 - 3) * 60
boundary = {'promql_expr_test' => [1, 2].map do |month|
  {'expr' => clock.fetch('expr'), 'eval_time' => "#{midnight + month - 1}m",
   'exp_samples' => [{'labels' => %Q({month="#{month}"}), 'value' => 1}]}
end}
File.write(File.join(dir, 'calendar.yaml'), YAML.dump('tests' => [test, boundary]))
