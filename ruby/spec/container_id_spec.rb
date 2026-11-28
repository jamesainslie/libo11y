# frozen_string_literal: true

require "spec_helper"

# The cases of python/tests/test_resource_detection.py, which the Python
# implementation runs against the same two parsers.
RSpec.describe "container.id detection" do
  resource = Libo11y::Internal::ResourceBuilder
  cid = "be522444b60caf2d3934b8b24b916a8a314f4b68d4595aa419874657e8d103f2"
  other = "3ef3e5a1bf1fc3f71e9d9df1a8b9f8a3b4b9e7f6a5d4c3b2a1908f7e6d5c4b3a"

  describe "in the text of /proc/self/cgroup" do
    {
      "cgroup v1 docker" => ["12:cpu,cpuacct:/docker/#{cid}\n", cid],
      "cgroup v1 kubernetes" => ["11:memory:/kubepods/burstable/pod0a1b2c3d-1111-2222-3333-444455556666/#{cid}\n", cid],
      "cgroup v2 docker systemd" => ["0::/system.slice/docker-#{cid}.scope\n", cid],
      "cgroup v2 cri-o" => ["0::/kubepods.slice/kubepods-burstable.slice/crio-#{cid}.scope\n", cid],
      "cgroup v2 containerd systemd" => ["0::/kubepods.slice/kubepods-pod0a1b.slice/cri-containerd-#{cid}.scope\n", cid],
      "containerd colon form" => ["0::/kubepods/burstable/pod0a1b/cri-containerd:#{cid}\n", cid],
      "podman payload" => ["0::/machine.slice/libpod-#{cid}.scope/container\n", cid],
      "first matching line wins" => ["12:cpu:/\n3:devices:/docker/#{cid}\n2:pids:/docker/#{other}\n", cid],
      "cgroup v2 namespaced root" => ["0::/\n", nil],
      "host login session" => ["0::/user.slice/user-1000.slice/session-3.scope\n", nil],
      "init scope" => ["0::/init.scope\n", nil],
      "63 hex digits" => ["0::/docker/#{cid[0, 63]}\n", nil],
      "65 hex digits" => ["0::/docker/#{cid}0\n", nil],
      "upper case hex" => ["0::/docker/#{cid.upcase}\n", nil],
      "not hex" => ["0::/docker/#{cid[0, 63]}g\n", nil],
      "empty file" => ["", nil]
    }.each do |name, (text, want)|
      it "reads #{name}" do
        expect(resource.container_id_from_cgroup(text)).to eq(want)
      end
    end
  end

  describe "in the text of /proc/self/mountinfo" do
    mount = ->(root, point) { "812 795 8:1 #{root} #{point} rw,relatime - ext4 /dev/sda1 rw\n" }
    overlay_root = "795 673 0:118 / / rw,relatime master:211 - overlay overlay " \
                   "rw,lowerdir=/var/lib/docker/overlay2/l/ABC,upperdir=/var/lib/docker/overlay2/#{other}/diff," \
                   "workdir=/var/lib/docker/overlay2/#{other}/work\n"
    {
      "docker" => [overlay_root + mount.call("/var/lib/docker/containers/#{cid}/resolv.conf", "/etc/resolv.conf") +
        mount.call("/var/lib/docker/containers/#{cid}/hostname", "/etc/hostname"), cid],
      "podman" => [mount.call("/containers/storage/overlay-containers/#{cid}/userdata/hostname", "/etc/hostname"), cid],
      "containerd" => [mount.call("/var/lib/containerd/io.containerd.grpc.v1.cri/sandboxes/#{cid}/hostname", "/etc/hostname"), cid],
      "overlay layer ids, which are not the container's" => [overlay_root, nil],
      "volume ids, which are not the container's" => [mount.call("/var/lib/docker/volumes/#{other}/_data", "/data"), nil],
      "a host bind mount" => [mount.call("/etc/hostname", "/etc/hostname"), nil],
      "a truncated line" => ["795 673 0:118 /\n", nil],
      "an empty file" => ["", nil]
    }.each do |name, (text, want)|
      it "reads #{name}" do
        expect(resource.container_id_from_mountinfo(text)).to eq(want)
      end
    end
  end

  it "asks the mount table when the cgroup file names no container, as under cgroup v2" do
    files = { "/proc/self/cgroup" => "0::/\n",
              "/proc/self/mountinfo" => "812 795 8:1 /var/lib/docker/containers/#{cid}/hostname /etc/hostname rw - ext4 /dev/sda1 rw\n" }

    expect(resource.detect_container_id(->(path) { files[path] })).to eq(cid)
    expect(resource.detect_container_id(->(_path) {})).to be_nil
    expect(resource.detect_container_id(->(path) { path.end_with?("cgroup") ? "12:cpu:/docker/#{other}\n" : files[path] })).to eq(other)
  end
end
