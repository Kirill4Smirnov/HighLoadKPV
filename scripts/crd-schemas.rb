# Use the schema of each served version from the CRDs installed with this platform.
require 'json'
require 'yaml'
require 'fileutils'

def strict_schema(node)
  if node['x-kubernetes-int-or-string']
    node['anyOf'] ||= [{'type' => 'integer'}, {'type' => 'string'}]
  end
  if node['properties']
    unless node['x-kubernetes-preserve-unknown-fields'] || node.key?('additionalProperties')
      node['additionalProperties'] = false
    end
    node['properties'].each_value { |field| strict_schema(field) }
  end
  %w[items additionalProperties].each { |k| strict_schema(node[k]) if node[k].is_a?(Hash) }
  %w[oneOf anyOf allOf].each { |k| Array(node[k]).each { |field| strict_schema(field) } }
end

out = ARGV.shift
# The standalone catalogue omits the recursive CustomResourceDefinition schema.
# Keep the original internal references and use Kubernetes ObjectMeta for custom kinds.
components = JSON.parse(File.read(ARGV.shift)).fetch('components')
schemas = components.fetch('schemas')
schemas.each_value { |schema| strict_schema(schema) }
crd = schemas.fetch('io.k8s.apiextensions-apiserver.pkg.apis.apiextensions.v1.CustomResourceDefinition')
FileUtils.mkdir_p(File.join(out, 'apiextensions.k8s.io'))
File.write(File.join(out, 'apiextensions.k8s.io/customresourcedefinition_v1.json'),
           JSON.generate(crd.merge('components' => components)))

ARGV.each do |path|
  YAML.load_stream(File.read(path)).compact.each do |object|
    next unless object['kind'] == 'CustomResourceDefinition'
    spec = object.fetch('spec')
    dir = File.join(out, spec.fetch('group'))
    FileUtils.mkdir_p(dir)
    spec.fetch('versions').select { |v| v['served'] }.each do |v|
      schema = v.fetch('schema').fetch('openAPIV3Schema')
      properties = schema.fetch('properties')
      properties['apiVersion'] = {'enum' => ["#{spec.fetch('group')}/#{v.fetch('name')}"]}
      properties['kind'] = {'enum' => [spec.dig('names', 'kind')]}
      properties['metadata'] = {'$ref' => '#/components/schemas/io.k8s.apimachinery.pkg.apis.meta.v1.ObjectMeta'}
      schema['components'] = components
      strict_schema(schema)
      file = "#{spec.dig('names', 'kind').downcase}_#{v.fetch('name')}.json"
      File.write(File.join(dir, file), JSON.generate(schema))
    end
  end
end
