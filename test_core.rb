# encoding: UTF-8
# Standalone test harness for TerrainReshaperCN geometry core.
# Stubs the SketchUp API so we can exercise pure-Ruby logic locally.
require 'stringio'

# ---- Stub SketchUp API ----
module Geom
  class Point3d
    attr_reader :x, :y, :z
    def initialize(x, y, z); @x, @y, @z = x.to_f, y.to_f, z.to_f; end
    def transform(_t); self; end
    def to_a; [@x, @y, @z]; end
  end
  class Vector3d; end
  class Transformation
    def initialize; end
    def *(other); self; end
  end
end

module Sketchup
  class Face; end
  class Group; end
  class ComponentInstance; end
  class Edge; end
  class Vertex; end
end

module Kernel
  alias_method :orig_require, :require
  def require(name)
    return false if name == 'sketchup.rb'
    orig_require(name)
  end
  def file_loaded?(_f); true; end   # skip UI registration block
  def file_loaded(_f); end
end

module UI
  def self.messagebox(*); end
end

SRC = File.read(File.join(__dir__, 'terrain_reshaper_cn.rb'))
eval(SRC, TOPLEVEL_BINDING, 'terrain_reshaper_cn.rb')

M = TerrainReshaperCN
$failures = 0
$checks = 0

def check(label, cond)
  $checks += 1
  unless cond
    $failures += 1
    puts "FAIL: #{label}"
  end
end

def approx(a, b, tol = 1e-6)
  (a - b).abs <= tol
end

# ---------------- Test 1: dedup_points (Goal 1) ----------------
pts = [[0,0,0], [0,0,0], [1,0,0], [1.0000001,0,0], [0,1,0], [0,0,0]]
d = M.dedup_points(pts, 1e-5)
check('dedup removes duplicates', d.length == 3)
check('dedup keeps first occurrence', d[0] == [0.0,0.0,0.0] && d[1] == [1.0,0.0,0.0])

# closing duplicate
pts2 = [[0,0,0], [1,0,0], [0,1,0], [0,0,0]]
d2 = M.dedup_points(pts2, 1e-9)
check('dedup removes closing point', d2.length == 3)

# ---------------- Test 2: polygon area ----------------
check('square area', approx(M.polygon_xy_area([[0,0,0],[2,0,0],[2,2,0],[0,2,0]]), 4.0))
check('triangle area', approx(M.polygon_xy_area([[0,0,0],[2,0,0],[0,2,0]]), 2.0))

# ---------------- Test 3: barycentric height ----------------
tri = [[0.0,0.0,0.0],[10.0,0.0,0.0],[0.0,10.0,5.0]]
check('barycenter height', approx(M.barycentric_height(2.5,2.5,tri), 1.25))
check('outside point nil', M.barycentric_height(20.0,20.0,tri).nil?)

# ---------------- Test 4: clipping (Goal 3) ----------------
tri = [[0.0,0.0,0.0],[10.0,0.0,0.0],[0.0,10.0,0.0]]
poly = M.clip_cell_to_triangle(-2.0,-2.0,5.0,5.0, tri, 1e-9)
check('clip produced polygon', poly.length >= 3)
check('clip area smaller than cell', M.polygon_xy_area(poly.map{|p| [p[0],p[1],0]}) < 25.0 + 1e-6)
# every clipped point inside triangle (barycentric not nil)
check('clip points inside triangle', poly.all? { |p| !M.barycentric_height(p[0],p[1],tri).nil? })

# ---------------- Test 5: choose_height (Goal 2) ----------------
vals = [[10.0, 0.9], [5.0, 0.8], [12.0, 0.7]]
check('top strategy', M.choose_height(vals, nil, 'top', 100) == 12.0)
check('bottom strategy', M.choose_height(vals, nil, 'bottom', 100) == 5.0)
check('auto continuity', M.choose_height(vals, 5.1, '自动', 1.0) == 5.0)
check('auto fallback flat', M.choose_height(vals, 99.0, '自动', 1.0) == 10.0)
check('empty vals', M.choose_height([], nil, '自动', 1.0).nil?)

# ---------------- Test 6: spatial index ----------------
tris = [
  [[0.0,0.0,0.0],[10.0,0.0,0.0],[0.0,10.0,0.0]],
  [[10.0,10.0,0.0],[20.0,10.0,0.0],[10.0,20.0,0.0]]
]
idx = M.build_index(tris, 0.0, 0.0, 20.0, 20.0, 4)
check('index finds triangle 0', M.candidates_at(idx, 1.0, 1.0).include?(0))
check('index finds triangle 1', M.candidates_at(idx, 11.0, 11.0).include?(1))
check('index outside empty', M.candidates_at(idx, 100.0, 100.0).empty?)

# ---------------- Test 7: adaptive quadtree (Goals 4 & 5) ----------------
module TerrainReshaperCN
  def height_at(x, y)
    # Flat terrain at z=0 except a steep ridge band near x in [4,6]
    if x >= 4.0 && x <= 6.0
      2.0 * (x - 4.0)
    else
      0.0
    end
  end
end

M.instance_variable_set(:@tris, tris)
M.instance_variable_set(:@normals, [[0,0,1],[0,0,1]])
M.instance_variable_set(:@minx, 0.0)
M.instance_variable_set(:@miny, 0.0)
M.instance_variable_set(:@maxx, 10.0)
M.instance_variable_set(:@maxy, 10.0)
M.instance_variable_set(:@step, 1.0)
M.instance_variable_set(:@nx, 10)
M.instance_variable_set(:@ny, 10)
M.instance_variable_set(:@max_level, 2)
M.instance_variable_set(:@rough_threshold, 0.35)
M.instance_variable_set(:@curv_threshold, 0.20)
M.instance_variable_set(:@index, idx)
M.instance_variable_set(:@zcache, {})
M.instance_variable_set(:@last_z, nil)
M.instance_variable_set(:@opts, {surface: '自动', continuity_tol: 3.0})
M.instance_variable_set(:@qstep, 1e-4)

M.build_quadtree
cells = M.instance_variable_get(:@cells)
check('quadtree has cells', cells && cells.length > 100)
levels = cells.keys.map { |k| k[0] }
check('quadtree refined near ridge', levels.include?(2))
check('quadtree kept flat areas at level 0', levels.include?(0))
check('quadtree max level respected', levels.max <= 2)

# 2:1 balance check on the level map
levels_map = M.instance_variable_get(:@levels)
balanced = levels_map.each_with_index.all? do |row, ix|
  row.each_with_index.all? do |lv, iy|
    [[-1,0],[1,0],[0,-1],[0,1]].all? do |dx, dy|
      nx = ix + dx; ny = iy + dy
      nx < 0 || ny < 0 || nx >= 10 || ny >= 10 || (levels_map[nx][ny] - lv).abs <= 1
    end
  end
end
check('quadtree 2:1 balanced', balanced)

# find a level-0 base cell adjacent to a finer cell -> must get a midpoint
transition = nil
levels_map.each_with_index do |row, ix|
  row.each_with_index do |lv, iy|
    next unless lv == 0
    [[-1,0],[1,0],[0,-1],[0,1]].each do |dx, dy|
      nx = ix + dx; ny = iy + dy
      if nx >= 0 && ny >= 0 && nx < 10 && ny < 10 && levels_map[nx][ny] == 1
        transition = [ix, iy]
        break
      end
    end
    break if transition
  end
  break if transition
end
check('found a coarse/fine transition', !transition.nil?)
if transition
  mid = M.cell_outline(0, transition[0], transition[1])
  check('coarse cell next to fine has midpoints', mid.length > 4)
end
# a fully-flat interior cell stays a quad
check('flat cell is a plain quad', M.cell_outline(0, 0, 0).length == 4)

# ---------------- Test 8: point-in-polygon / area of outline ----------------
outline = M.cell_outline(0, 0, 0)
check('outline has 4+ points', outline.length >= 4)

# ---------------- Result ----------------
puts "\n#{ $checks - $failures }/#{ $checks } checks passed."
exit($failures == 0 ? 0 : 1)
