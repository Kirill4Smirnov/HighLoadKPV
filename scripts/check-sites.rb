require_relative 'manifests'

dir = ARGV.fetch(0)
set = YAML.load_file('deploy/argocd/pop.yaml').fetch('spec')
sites = set.dig('generators', 0, 'list', 'elements')
assert(sites.map { |s| s.fetch('pop') }.uniq.size == 20, 'PoP list')
apps = sites.map do |site|
  assert(%w[near distant].include?(site['link']), 'invalid RTT class')
  rendered = JSON.generate(set['template']).gsub(/\{\{ \.(\w+) \}\}/) { site.fetch($1) }
  app = JSON.parse(rendered).merge('apiVersion' => 'argoproj.io/v1alpha1', 'kind' => 'Application')
  source = app.dig('spec', 'sources', 0)
  helm = source.fetch('helm')
  args = ['--namespace', app.dig('spec', 'destination', 'namespace'), '--kube-version', ARGV.fetch(1),
          '-f', File.join(source['path'], helm['valueFiles'].first)]
  helm['parameters'].each { |p| args.push('--set-string', "#{p['name']}=#{p['value']}") }
  name = "pop-#{site['pop']}"
  assert(system('helm', 'lint', source['path'], *args, out: File::NULL), "lint #{name}")
  assert(system('helm', 'template', helm['releaseName'], source['path'], *args,
                out: File.join(dir, "#{name}.yaml")), "render #{name}")
  container = pod(find(read_objects(dir, name), 'Deployment'))['containers'].first
  env = container['env'].map { |v| v.values_at('name', 'value') }.to_h
  assert(env.values_at('POP_ID', 'CDN_SYNC_LINK') == site.values_at('pop', 'link'), "bad parameters for #{name}")
  app
end
File.write(File.join(dir, 'sites.yaml'), YAML.dump_stream(*apps))
puts "#{apps.size} PoP releases: lint, template and parameters OK"
