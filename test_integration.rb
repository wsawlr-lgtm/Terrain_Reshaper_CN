# encoding: UTF-8
# End-to-end test: mocks the SketchUp model/entities API and runs the full plugin.
require 'set'
class Numeric
  def mm; self * 0.0393701; end
end

# ---------------- Mock SketchUp API ----------------
module Geom
  class Point3d
    attr_reader :x, :y, :z
    def initialize(x, y, z); @x, @y, @z = x.to_f, y.to_f, z.to_f; end
    def transform(_t); self; end
    def to_a; [@x, @y, @z]; end
    def ==(o); o.is_a?(Point3d) && @x == o.x && @y == o.y && @z == o.z; end
  end
  class Vector3d; end
  class Transformation
    def initialize; end
    def *(o); self; end
  end
end

module Mock
  class Normal
    attr_reader :x, :y, :z
    def initialize(x, y, z); @x, @y, @z = x, y, z; end
    def dot(o); @x * o.x + @y * o.y + @z * o.z; end
  end

  class Vertex
    attr_reader :position
    def initialize(p); @position = p; end
  end

  class Edge
    attr_accessor :hidden
    attr_reader :start, :end, :faces
    def initialize(a, b)
      @start = Vertex.new(a); @end = Vertex.new(b)
      @faces = []; @hidden = false
    end
    def add_face(f); @faces << f unless @faces.include?(f); end
    def valid?; true; end
  end

  class Face
    attr_reader :vertices, :edges
    def initialize(points, edges)
      @points = points
      @vertices = points.map { |p| Vertex.new(p) }
      @edges = edges
      edges.each { |e| e.add_face(self) }
    end
    def valid?; true; end
    def area
      s = 0.0
      @points.each_index do |i|
        a = @points[i]; b = @points[(i + 1) % @points.length]
        s += a.x * b.y - b.x * a.y
      end
      (s * 0.5).abs
    end
    def normal
      a, b, c = @points[0], @points[1], @points[2]
      ux = b.x - a.x; uy = b.y - a.y; uz = b.z - a.z
      vx = c.x - a.x; vy = c.y - a.y; vz = c.z - a.z
      nx = uy * vz - uz * vy; ny = uz * vx - ux * vz; nz = ux * vy - uy * vx
      len = Math.sqrt(nx * nx + ny * ny + nz * nz)
      len > 0 ? Normal.new(nx / len, ny / len, nz / len) : Normal.new(0.0, 0.0, 1.0)
    end
  end

  class Entities
    attr_reader :faces, :edges, :vertices, :groups
    def initialize
      @faces = []; @edges = {}; @vertices = {}; @groups = []
      @edge_key = {}
    end
    def add_face(points)
      pts = points.map { |p| [p.x, p.y, p.z].map { |v| (v * 1e6).round / 1e6 } }
      # reject duplicates like SketchUp
      return nil if pts.uniq.length != pts.length
      uniq = []
      pts.each { |p| uniq << p unless uniq.include?(p) }
      return nil if uniq.length < 3
      # remove closing duplicate
      uniq.pop if uniq.length > 2 && uniq.first == uniq.last
      return nil if uniq.length < 3
      face_edges = []
      uniq.each_index do |i|
        a = uniq[i]; b = uniq[(i + 1) % uniq.length]
        key = [a, b].sort
        edge = @edge_key[key]
        unless edge
          p1 = Geom::Point3d.new(*a); p2 = Geom::Point3d.new(*b)
          edge = Edge.new(p1, p2)
          @edge_key[key] = edge
          @edges[key] = edge
        end
        face_edges << edge
      end
      f = Face.new(uniq.map { |p| Geom::Point3d.new(*p) }, face_edges)
      @faces << f
      f
    end
    def grep(klass)
      case klass.to_s
      when 'Sketchup::Face' then @faces
      when 'Sketchup::Edge' then @edges.values
      when 'Sketchup::Vertex'
        vs = {}
        @edges.values.each do |e|
          [e.start, e.end].each do |v|
            k = [v.position.x, v.position.y, v.position.z].map { |x| (x * 1e6).round / 1e6 }
            vs[k] ||= v
          end
        end
        vs.values
      else []
      end
    end
    def add_group
      g = Group.new(self)
      @groups << g
      g
    end
  end

  class Group
    attr_reader :entities
    def initialize(parent)
      @entities = Entities.new
      @parent = parent
    end
    def name=(n); @name = n; end
    def tag=(t); @tag = t; end
    def layer=(l); @layer = l; end
    def erase!; @erased = true; end
    def valid?; !@erased; end
  end

  class Selection
    def initialize(items); @items = items; end
    def empty?; @items.empty?; end
    def to_a; @items; end
  end

  class Model
    attr_reader :selection
    def initialize(selection, ents)
      @selection = selection
      @active_entities = ents
    end
    def active_entities; @active_entities; end
    def respond_to?(m); %i[tags active_tag].include?(m.to_sym) || super; end
    def tags; TagList.new; end
    def active_tag; Struct.new(:name).new('Layer0'); end
    def start_operation(*); end
    def commit_operation; end
    def abort_operation; end
  end

  class TagList
    def map(&_b); ['Layer0']; end
    def [](n); n; end
    def add(n); n; end
  end
end

module Sketchup
  Face = Class.new; Group = Class.new; ComponentInstance = Class.new
  Edge = Class.new; Vertex = Class.new
  def self.active_model; $mock_model; end
end

module UI
  def self.messagebox(msg); $messages ||= []; $messages << msg; end
  def self.inputbox(*args)
    $inputbox_calls = ($inputbox_calls || 0) + 1
    $last_inputbox = args
    $input_values ||= ['Layer0', '是', '否', '是', '100', '是', '2', '自动']
  end
  class Command
    def initialize(*); end
    def tooltip=(*); end
    def status_bar_text=(*); end
    def small_icon=(*); end
    def large_icon=(*); end
  end
  class Toolbar
    def initialize(*); end
    def add_item(*); end
    def show; end
  end
  def self.menu(*); Menu.new; end
  class Menu
    def add_item(*); end
  end
end

module Kernel
  alias_method :orig_require, :require
  def require(n); return false if n == 'sketchup.rb'; orig_require(n); end
  def file_loaded?(_f); true; end
  def file_loaded(_f); end
end

eval(File.read(File.join(__dir__, 'terrain_reshaper_cn.rb')), TOPLEVEL_BINDING, 'terrain_reshaper_cn.rb')
M = TerrainReshaperCN

# ---------------- Build a synthetic terrain source face ----------------
# A 20x20 flat square with a pyramidal hill in the middle, as triangles.
source_ents = Mock::Entities.new
triangles = []
# flat ground ring: grid 4x4, each cell 2 triangles, hill height at center
n = 8
grid = []
(0..n).each do |i|
  row = []
  (0..n).each do |j|
    x = i * 2.5; y = j * 2.5
    dx = (x - 10.0).abs; dy = (y - 10.0).abs
    z = [0.0, 8.0 - (dx + dy) * 1.6].max
    row << [x, y, z]
  end
  grid << row
end
(0...n).each do |i|
  (0...n).each do |j|
    a = grid[i][j]; b = grid[i + 1][j]; c = grid[i + 1][j + 1]; d = grid[i][j + 1]
    triangles << [a, b, c] << [a, c, d]
  end
end

# Fake source face whose outer_loop vertices cover the terrain
class FakeFace < Sketchup::Face
  attr_reader :outer_loop
  def initialize(tris)
    pts = tris.flatten(1)
    xs = pts.map { |p| p[0] }; ys = pts.map { |p| p[1] }; zs = pts.map { |p| p[2] }
    corners = [[xs.min, ys.min, zs.min], [xs.max, ys.min, zs.min],
               [xs.max, ys.max, zs.min], [xs.min, ys.max, zs.min]]
    loop = Struct.new(:vertices).new(corners.map { |p| Struct.new(:position).new(Geom::Point3d.new(*p)) })
    @outer_loop = loop
  end
end
source_face = FakeFace.new(triangles)
selection = Mock::Selection.new([source_face])
$mock_model = Mock::Model.new(selection, Mock::Entities.new)

$messages = []
M.run

puts "UI message:"
puts $messages.last
group = $mock_model.active_entities.faces # run creates a group; check via captured group
# Find the created group through the module's internals is hard; check the message for success.
checks = 0; fails = 0
def ck(label, cond); $c = ($c || 0) + 1; $f = ($f || 0) + 1 unless cond; puts "FAIL: #{label}" unless cond; end

last = $messages.last.to_s
ck('run completed without error', !last.include?('处理失败'))
ck('run generated faces', last.include?('完成'))
ck('inputbox was shown once', $inputbox_calls == 1)
ck('inputbox had 8 prompts', $last_inputbox && $last_inputbox[0].length == 8)

if ENV['DEBUG_NORMALS']
  groups = $mock_model.active_entities.groups
  gen = groups[0].entities
  gen.faces.first(6).each do |f|
    n = f.normal
    pts = f.vertices.map { |v| [v.position.x, v.position.y].map { |x| x.round(2) } }
    puts "face #{pts.inspect} normal=(#{n.x.round(2)},#{n.y.round(2)},#{n.z.round(2)})"
  end
end

groups = $mock_model.active_entities.groups
ck('a group was created', groups.length == 1)
if groups.length == 1
  gen = groups[0].entities
  ck('many faces generated', gen.faces.length > 20)
  ck('no degenerate faces', gen.faces.all? { |f| f.area > 1e-8 })
  stats = M.quality_stats(gen, 1e-4)
  ck('no non-manifold edges', stats[:nonmanifold] == 0)
  ck('no flipped normals', stats[:flipped] == 0)
  puts "generated faces: #{gen.faces.length}, edges: #{gen.edges.length}"
  puts "quality: #{M.quality_report(stats)}"
end

puts "\n#{ ($c || 0) - ($f || 0) }/#{ $c || 0 } integration checks passed."
exit(($f || 0) == 0 ? 0 : 1)
