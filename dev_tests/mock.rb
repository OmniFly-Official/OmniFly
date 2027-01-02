# Minimal SketchUp API taklidi (yalnız testte kullanılır)
require 'zlib'
require 'fileutils'
$LOAD_PATH.unshift File.join(__dir__, 'stubs')
MB_OK=0; MB_YESNO=4; IDYES=6; IDNO=7; MF_CHECKED=8; MF_UNCHECKED=0
PAGE_USE_CAMERA=1; GL_LINES=1
class Numeric
  def m; self * 39.37007874015748; end
  def mm; self * 0.03937007874015748; end
  def cm; self * 0.3937007874015748; end
  def degrees; self * Math::PI / 180; end
  def radians; self * 180 / Math::PI; end
  def to_l; self; end
end
module Geom
  class XYZ
    attr_accessor :x,:y,:z
    def initialize(x=0,y=0,z=0); x,y,z=x if x.is_a?(Array); @x,@y,@z=x.to_f,y.to_f,z.to_f; end
    def to_a; [x,y,z]; end
    def length; Math.sqrt(x*x+y*y+z*z); end
    def clone; self.class.new(x,y,z); end
    def normalize; l=length; l==0 ? clone : self.class.new(x/l,y/l,z/l); end
    def normalize!; n=normalize; @x,@y,@z=n.to_a; self; end
    def angle_between(o); d=(x*o.x+y*o.y+z*o.z)/(length*o.length); Math.acos(d.clamp(-1,1)); end
  end
  class Point3d < XYZ
    def offset(v, d=nil); s = d ? d/v.length : 1; Point3d.new(x+v.x*s,y+v.y*s,z+v.z*s); end
    def distance(o); Math.sqrt((x-o.x)**2+(y-o.y)**2+(z-o.z)**2); end
    def -(o); Vector3d.new(x-o.x,y-o.y,z-o.z); end
    def +(o); Point3d.new(x+o.x,y+o.y,z+o.z); end
    def self.linear_combination(a,p,b,q); Point3d.new(a*p.x+b*q.x,a*p.y+b*q.y,a*p.z+b*q.z); end
  end
  class Vector3d < XYZ; end
end
module UI
  class << self
    attr_accessor :timers, :messages, :answer_box, :answer_input, :on_modal, :menus, :toolbars, :open_path, :clock
    def reset; @timers={}; @seq=0; @messages=[]; @answer_box=IDYES; @answer_input=nil; @on_modal=nil; end
    def start_timer(sec, repeat=false, &blk); @seq+=1; @timers[@seq]={sec:sec,repeat:repeat,blk:blk}; @seq; end
    def stop_timer(id); @timers.delete(id); nil; end
    # Her tetik: SketchUp gibi, tekrarsız zamanlayıcı blok BİTİNCE silinir.
    def fire(id)
      t=@timers[id] or return
      t[:blk].call
      @timers.delete(id) unless t[:repeat]
    end
    def pump(rounds=1); rounds.times { @timers.keys.each { |id| fire(id) } }; end
    def modal
      # Pencere açıkken zamanlayıcılar çalışmaya devam eder (SketchUp davranışı).
      @depth = (@depth || 0) + 1
      if @depth == 1
        @on_modal&.call
        pump(3)
      end
      @depth -= 1
    end
    def messagebox(text, type=MB_OK); @messages << text; modal; type==MB_YESNO ? @answer_box : 1; end
    def inputbox(prompts, defaults, lists=nil, title=nil); @messages << "input:#{title || lists}"; modal
      @answer_input == :cancel ? false : (@answer_input || defaults); end
    def openpanel(*); modal; @open_path; end
    def savepanel(*); modal; nil; end
    def menu(n); @menus[n] ||= Menu.new(n); end
  end
  class Menu
    attr_reader :name,:items,:subs
    def initialize(n); @name=n; @items=[]; @subs=[]; end
    def add_item(x, &b); @items << [x.is_a?(Command) ? x.text : x, b || x.blk]; x; end
    def add_submenu(n); m=Menu.new(n); @subs<<m; @items << [m, nil]; m; end
    def add_separator; @items << ['-', nil]; end
  end
  class Command
    attr_accessor :small_icon,:large_icon,:tooltip,:status_bar_text
    attr_reader :text,:blk,:proc_v
    def initialize(t,&b); @text=t; @blk=b; end
    def set_validation_proc(&b); @proc_v=b; end
    def click; @blk.call; end
  end
  class Toolbar
    attr_reader :items
    def initialize(n); @items=[]; UI.toolbars << self; end
    def add_item(c); @items<<c; end
    def show; end
    def restore; end
  end
  class HtmlDialog
    STYLE_DIALOG=0
    class << self; attr_accessor :all; end
    self.all=[]
    attr_reader :callbacks, :html
    def initialize(*); @callbacks={}; @vis=false; HtmlDialog.all << self; end
    def set_html(h); @html=h; end
    def add_action_callback(n,&b); @callbacks[n]=b; end
    def set_on_closed(&b); end
    def show; @vis=true; end
    def center; end
    def close; @vis=false; end
    def visible?; @vis; end
    def bring_to_front; end
    def execute_script(*); end
  end
  self.menus={}; self.toolbars=[]; reset
end
module Sketchup
  class Entity
    attr_accessor :name, :hidden, :layer
    def initialize; @attrs={}; @valid=true; @hidden=false; end
    def get_attribute(d,k,dflt=nil); @attrs.fetch([d,k], dflt); end
    def set_attribute(d,k,v); @attrs[[d,k]]=v; end
    def valid?; @valid; end
    def hidden?; @hidden; end
    def erase!; @valid=false; @owner&.delete(self); end
    attr_accessor :owner
  end
  class Edge < Entity; end
  class Group < Entity
    attr_reader :entities
    def initialize; super; @entities=Entities.new; end
  end
  class ComponentInstance < Entity; end
  class Entities
    include Enumerable
    def initialize; @list=[]; end
    def each(&b); @list.each(&b); end
    def delete(e); @list.delete(e); end
    def add_group(*); g=Group.new; g.owner=self; @list<<g; g; end
    def add_line(*); e=Edge.new; @list<<e; e; end
    def erase_entities(a); a.each(&:erase!); end
  end
  class Camera
    attr_accessor :eye,:target,:up,:fov,:aspect_ratio,:height
    attr_writer :perspective
    def initialize(eye=Geom::Point3d.new(0,0,100), target=Geom::Point3d.new(0,100,100), up=Geom::Vector3d.new(0,0,1), persp=true, fov=35.0)
      @eye,@target,@up,@perspective,@fov,@aspect_ratio,@height=eye,target,up,persp,fov,0.0,100.0
    end
    def perspective?; @perspective; end
    def perspective=(v); @perspective=v; end
    def set(e,t,u); @eye,@target,@up=e,t,u; end
    def direction; (target-eye).normalize; end
    def is_2d?; false; end
  end
  class View
    attr_reader :camera, :writes
    attr_accessor :fail_at, :active_writes, :face_writer
    def initialize; @camera=Camera.new; @writes=[]; end
    def camera=(c); @camera=c; end
    def refresh; end
    def invalidate; end
    def vpwidth; 1280; end
    def vpheight; 720; end
    def write_image(h)
      $trace << [:write, File.basename(h[:filename]), h[:antialias]]
      return false if @fail_at && @writes.length + 1 >= @fail_at
      @writes << h
      Mock.png(h[:filename], @camera, 64)
      true
    end
  end
  class Page
    attr_accessor :name,:transition_time,:delay_time,:use_camera,:use_hidden_objects,:camera
    def initialize(n); @name=n; @camera=Camera.new; @attrs={}; end
    def update(*); true; end
    def set_visibility(*); end
    def set_drawingelement_visibility(*); end
    def set_attribute(d,k,v); @attrs[[d,k]]=v; end
    def get_attribute(d,k,v=nil); @attrs.fetch([d,k],v); end
  end
  class Pages
    include Enumerable
    attr_accessor :selected_page
    def initialize; @l=[]; end
    def each(&b); @l.each(&b); end
    def count; @l.length; end
    def size; @l.length; end
    def add(n,*); p=Page.new(n); @l<<p; p; end
    def erase(p); @l.delete(p); end
    def [](i); @l[i]; end
  end
  class Layers
    def initialize; @h={}; end
    def [](n); @h[n]; end
    def add(n); @h[n]=Entity.new; end
  end
  class Selection
    include Enumerable
    def initialize; @l=[]; end
    def each(&b); @l.each(&b); end
    def empty?; @l.empty?; end
    def length; @l.length; end
    def first; @l.first; end
  end
  class Model
    attr_reader :entities,:pages,:active_view,:shadow_info,:ops,:layers,:selection,:options,:open_op,:tool
    def initialize
      @entities=Entities.new; @pages=Pages.new; @active_view=View.new; @layers=Layers.new; @selection=Selection.new
      @shadow_info={'UseSunForAllShading'=>false,'Light'=>50,'Dark'=>20}
      @options={'PageOptions'=>{'ShowTransition'=>true}}; @attrs={}; @ops=[]; @open_op=nil
    end
    def start_operation(n,*a); raise "nested operation #{@open_op} -> #{n}" if @open_op; @open_op=n; $trace << [:op,n,a]; end
    def commit_operation; @ops << @open_op; @open_op=nil; true; end
    def abort_operation; @open_op=nil; true; end
    def get_attribute(d,k,v=nil); @attrs.fetch([d,k],v); end
    def set_attribute(d,k,v); @attrs[[d,k]]=v; end
    def select_tool(t); @tool=t; end
    def active_path; nil; end
    def close_active; false; end
    def valid?; true; end
    def number_faces; 1000; end
    def bounds; nil; end
  end
  class InputPoint; end
  class AppObserver; end
  class << self
    attr_accessor :active_model, :status_text, :defaults
    def read_default(s,k,d=nil); (@defaults||={}).fetch([s,k],d); end
    def write_default(s,k,v); (@defaults||={})[[s,k]]=v; end
    def add_observer(*); end
    def version; '24.0'; end
  end
end
class SketchupExtension; def initialize(*); end; end
def file_loaded?(f); ($loaded ||= {})[f]; end
def file_loaded(f); ($loaded ||= {})[f]=true; end

module Mock
  DIRS=[]
  # Kameranın gördüğü dünya yönünü renge çevirir: rgb = (yön+1)/2
  def self.png(path, cam, n)
    f=(cam.target-cam.eye).normalize; u=cam.up.normalize
    cross=->(a,b){Geom::Vector3d.new(a.y*b.z-a.z*b.y, a.z*b.x-a.x*b.z, a.x*b.y-a.y*b.x).normalize}
    r=cross.(f,u); u=cross.(r,f)
    t=Math.tan(cam.fov*Math::PI/360)
    raw=+''.b
    n.times do |j|
      raw << "\0".b
      v=(1-2.0*j/(n-1))*t
      n.times do |i|
        h=(2.0*i/(n-1)-1)*t
        x=f.x+h*r.x+v*u.x; y=f.y+h*r.y+v*u.y; z=f.z+h*r.z+v*u.z
        l=Math.sqrt(x*x+y*y+z*z)
        raw << [x,y,z].map{|c| ((c/l+1)*127.5).round}.pack('C3')
      end
    end
    chunk=->(t_,d){[d.bytesize].pack('N')+t_+d+[Zlib.crc32(t_+d)].pack('N')}
    File.binwrite(path, "\x89PNG\r\n\x1a\n".b + chunk.('IHDR',[n,n,8,2,0,0,0].pack('NNC5')) + chunk.('IDAT',Zlib::Deflate.deflate(raw)) + chunk.('IEND',''.b))
  end
end
$trace=[]
Sketchup.active_model = Sketchup::Model.new
