require 'sketchup.rb'
require 'extensions.rb'
module OmniFlyRelease
  unless file_loaded?(__FILE__)
    ext = SketchupExtension.new('OmniFly', 'omnifly/omnifly_rev35')
    ext.description = 'Cinematic drone/walk camera tools, controller mapping, smooth route preview and 360 PhotoSphere workflow.'
    ext.version = '36.2.0'
    ext.creator = 'OmniFly'
    Sketchup.register_extension(ext, true)
    file_loaded(__FILE__)
  end
end
