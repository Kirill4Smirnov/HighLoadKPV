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

def pod(deploy)
  deploy.dig('spec', 'template', 'spec')
end
