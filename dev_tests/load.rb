require_relative 'mock'
SRC = ENV['SRC']
ENV['APPDATA'] ||= Dir.mktmpdir('appdata')
ENV['USERPROFILE'] = Dir.mktmpdir('home')
FileUtils.mkdir_p(File.join(ENV['USERPROFILE'],'Desktop'))
require 'tmpdir'
require File.join(SRC,'omnifly_rev35.rb')
R = DroneFlightRig
