package cli_test

import (
	"bufio"
	"bytes"
	"context"
	"encoding/base64"
	"fmt"
	"io"
	"net"
	"os"
	"path/filepath"
	"strings"
	"testing"

	dockertypes "github.com/docker/docker/api/types"
	"github.com/docker/docker/api/types/common"
	"github.com/docker/docker/api/types/container"
	"github.com/docker/docker/api/types/image"
	"github.com/docker/docker/api/types/network"
	v1 "github.com/opencontainers/image-spec/specs-go/v1"
	"github.com/spf13/afero"
	"github.com/stretchr/testify/require"
	"k8s.io/mount-utils"
	testingexec "k8s.io/utils/exec/testing"

	"github.com/coder/envbox/cli"
	"github.com/coder/envbox/cli/clitest"
	"github.com/coder/envbox/dockerutil"
	"github.com/coder/envbox/xunix"
	"github.com/coder/envbox/xunix/xunixfake"
)

func TestDocker(t *testing.T) {
	t.Parallel()

	// Test the basic use case. This test doesn't test much beyond
	// establishing that the framework is returning a default
	// successful test. This makes it easier for individual tests
	// to test various criteria of the command without extensive
	// setup.
	t.Run("OK", func(t *testing.T) {
		t.Parallel()

		ctx, cmd := clitest.New(t, "docker",
			"--image=ubuntu",
			"--username=root",
			"--agent-token=hi",
		)

		called := make(chan struct{})
		execer := clitest.Execer(ctx)
		execer.AddCommands(&xunixfake.FakeCmd{
			FakeCmd: &testingexec.FakeCmd{
				Argv: []string{
					"sysbox-mgr",
				},
			},
			WaitFn: func() error { close(called); select {} }, //nolint:revive
		})

		err := cmd.ExecuteContext(ctx)
		<-called
		require.NoError(t, err)
		execer.AssertCommandsCalled(t)
	})

	t.Run("Images", func(t *testing.T) {
		t.Parallel()

		type testcase struct {
			name    string
			image   string
			success bool
		}

		testcases := []testcase{
			{
				name:    "Repository",
				image:   "ubuntu",
				success: true,
			},
			{
				name:    "RepositoryPath",
				image:   "ubuntu/ubuntu",
				success: true,
			},

			{
				name:    "RepositoryLatest",
				image:   "ubuntu:latest",
				success: true,
			},
			{
				name:    "RepositoryTag",
				image:   "ubuntu:24.04",
				success: true,
			},
			{
				name:    "RepositoryPathTag",
				image:   "ubuntu/ubuntu:18.04",
				success: true,
			},
			{
				name:    "RegistryRepository",
				image:   "gcr.io/ubuntu",
				success: true,
			},
			{
				name:    "RegistryRepositoryTag",
				image:   "gcr.io/ubuntu:24.04",
				success: true,
			},
			{
				name:    "RegistryRepositorySha",
				image:   "gcr.io/images/helloworld@sha256:13e101dd511a26a2147e123456bdff5845c9461aaa53d856845745b063001234",
				success: true,
			},
		}

		for _, tc := range testcases {
			tc := tc
			t.Run(tc.name, func(t *testing.T) {
				t.Parallel()

				ctx, cmd := clitest.New(t, "docker",
					"--image="+tc.image,
					"--username=root",
					"--agent-token=hi",
				)

				called := make(chan struct{})
				execer := clitest.Execer(ctx)
				client := clitest.DockerClient(t, ctx)
				execer.AddCommands(&xunixfake.FakeCmd{
					FakeCmd: &testingexec.FakeCmd{
						Argv: []string{
							"sysbox-mgr",
						},
					},
					WaitFn: func() error { close(called); select {} }, //nolint:revive
				})

				var created bool
				client.ContainerCreateFn = func(_ context.Context, conf *container.Config, _ *container.HostConfig, _ *network.NetworkingConfig, _ *v1.Platform, _ string) (container.CreateResponse, error) {
					created = true
					require.Equal(t, tc.image, conf.Image)
					return container.CreateResponse{}, nil
				}

				err := cmd.ExecuteContext(ctx)
				if !tc.success {
					require.Error(t, err)
					return
				}

				<-called
				require.NoError(t, err)
				require.True(t, created, "container create fn not called")
				execer.AssertCommandsCalled(t)
			})
		}
	})

	// Test that dockerd is configured correctly.
	t.Run("DockerdConfigured", func(t *testing.T) {
		t.Parallel()

		var (
			nl         = clitest.GetNetLink(t)
			bridgeCIDR = "172.31.0.129/30"
		)

		ctx, cmd := clitest.New(t, "docker",
			"--image=ubuntu",
			"--username=root",
			"--agent-token=hi",
			fmt.Sprintf("--bridge-cidr=%s", bridgeCIDR),
		)

		// dockerd is launched via an unshare wrapper that exec's into
		// dockerd with these args. The expected argv is specified inline
		// (including the full shell script) so this test fails loudly if
		// the wrapper changes; TestWrapDockerdCmd covers the wrapper
		// structure independently.
		const expectedShellScript = `envbox_max_attempts=100
# shellcheck shell=sh
# shellcheck disable=SC2154 # envbox_max_attempts is prepended by the Go caller

# cgroup v2: enable nesting. Mirrors moby's hack/dind L61-79
# (https://github.com/moby/moby/blob/8d9e3502aba39127e4d12196dae16d306f76993d/hack/dind#L61-L79),
# bounded by envbox_max_attempts.
if [ -f /sys/fs/cgroup/cgroup.controllers ]; then
	# Some runtimes already root /sys/fs/cgroup at "/" after unsharing the
	# cgroup namespace; remounting it again fails with EBUSY. Only remount
	# when it's still rooted at a nested host path.
	# When mounts are stacked at /sys/fs/cgroup, the visible mount is the
	# one whose ID is not another same-location mount's parent (see
	# proc_pid_mountinfo(5)).
	get_cgroup_mount_root() {
		awk '
			$5 == "/sys/fs/cgroup" { root[$1] = $4; isparent[$2] = 1 }
			END { for (id in root) if (!(id in isparent)) print root[id] }
		' /proc/self/mountinfo
	}
	if [ "$(get_cgroup_mount_root)" != "/" ]; then
		# Remount /sys/fs/cgroup so the new cgroup namespace's view becomes the
		# fs root; inner container cgroups end up under the envbox container's
		# cgroup on the host. A regular unmount can fail with EBUSY on runtimes
		# that retain references to the inherited mount. A lazy detach keeps
		# retained references valid while freeing the mount point for a correctly
		# rooted replacement.
		# If neither unmount method can detach the inherited mount, re-enter the
		# parent cgroup namespace before starting dockerd. This keeps the namespace
		# and mount aligned, preserving workspace functionality at the cost of
		# potentially incorrect inner container cgroup attribution.
		if ! umount /sys/fs/cgroup; then
			echo "envbox: normal umount of /sys/fs/cgroup failed; trying lazy detach" >&2
			if ! umount -l /sys/fs/cgroup; then
				echo "envbox: failed to detach /sys/fs/cgroup; falling back to the original cgroup namespace (inner container cgroup attribution may be incorrect)" >&2
				# exec replaces this shell, so the remount and nesting setup below
				# are not run.
				exec nsenter --target "$PPID" --cgroup -- "$0" "$@"
			fi
		fi
		mount -t cgroup2 cgroup /sys/fs/cgroup || { echo "envbox: failed to mount cgroup2 on /sys/fs/cgroup" >&2; exit 1; }
		cgroup_mount_root=$(get_cgroup_mount_root)
		if [ "$cgroup_mount_root" != "/" ]; then
			# The inherited mount is already detached, so re-entering the parent
			# cgroup namespace would not restore the original namespace/mount
			# alignment.
			echo "envbox: cgroup2 mount root is '$cgroup_mount_root' after remount" >&2
			exit 1
		fi
	fi

	# move the processes from the root group to the /init group,
	# otherwise writing subtree_control fails with EBUSY.
	# An error during moving non-existent process (i.e., "cat") is ignored.
	mkdir -p /sys/fs/cgroup/init || { echo "envbox: failed to mkdir /sys/fs/cgroup/init" >&2; exit 1; }
	# this happens in a loop because things like "docker exec" on our dind
	# container will create new processes, which creates a race between our
	# moving everything to "init" and enabling subtree_control
	envbox_attempts=0
	while ! {
		# move the processes from the root group to the /init group,
		# otherwise writing subtree_control fails with EBUSY.
		# An error during moving non-existent process (i.e., "cat") is ignored.
		xargs -rn1 < /sys/fs/cgroup/cgroup.procs > /sys/fs/cgroup/init/cgroup.procs || :
		# enable controllers
		sed -e 's/ / +/g' -e 's/^/+/' < /sys/fs/cgroup/cgroup.controllers \
			> /sys/fs/cgroup/cgroup.subtree_control
	}; do
		envbox_attempts=$((envbox_attempts + 1))
		if [ "$envbox_attempts" -ge "$envbox_max_attempts" ]; then
			echo "envbox: failed to enable cgroup.subtree_control after $envbox_attempts attempts" >&2
			exit 1
		fi
	done
fi
exec "$0" "$@"
`
		expectedArgv := []string{
			"unshare",
			"--cgroup",
			"/bin/sh",
			"-c",
			expectedShellScript,
			"dockerd",
			"--debug",
			"--log-level=debug",
			fmt.Sprintf("--mtu=%d", nl.Attrs().MTU),
			"--userns-remap=coder",
			"--storage-driver=overlay2",
			fmt.Sprintf("--bip=%s", bridgeCIDR),
		}

		execer := clitest.Execer(ctx)
		execer.AddCommands(&xunixfake.FakeCmd{
			FakeCmd: &testingexec.FakeCmd{
				Argv: expectedArgv,
			},
		})

		err := cmd.ExecuteContext(ctx)
		require.NoError(t, err)
		execer.AssertCommandsCalled(t)
	})

	// Test that the oom_score_adj of the envbox
	// process is set to an extremely undesirable
	// number for the OOM killer.
	t.Run("SetOOMScore", func(t *testing.T) {
		t.Parallel()

		ctx, cmd := clitest.New(t, "docker",
			"--image=ubuntu",
			"--username=root",
			"--agent-token=hi",
		)

		fs := clitest.FS(ctx)

		err := cmd.ExecuteContext(ctx)
		require.NoError(t, err)

		score, err := afero.ReadFile(fs, "/proc/self/oom_score_adj")
		require.NoError(t, err)
		require.Equal(t, []byte("-1000"), score)
	})

	// Test that user-provided env vars are passed through.
	// It is valid to specify a wildcard so that all matching
	// env vars are passed through.
	t.Run("PassesThroughEnvVars", func(t *testing.T) {
		t.Parallel()
		var (
			cntEnvs = []string{
				"FOO",
				"CODER_VAR",
				"bar",
				// Test that wildcard works.
				"KUBERNETES_*",
				"US_*",
			}

			expectedEnvs = []string{
				"CODER_AGENT_TOKEN=hi",
				"CODER_AGENT_SUBSYSTEM=envbox,exectrace", // sorted
				"FOO=bar",
				"CODER_VAR=baz",
				"bar=123",
				"KUBERNETES_SERVICE_HOST=10.0.0.1",
				"KUBERNETES_PORT=tcp://10.0.0.1:443",
				"KUBERNETES_PORT_443_TCP_PORT=443",
			}

			osEnvs = (append([]string{
				"USER=root",
				"USA=yay",
				"HOME=/root",
				"PATH=/usr/bin:/sbin:/bin",
				// Envbox should add to this.
				"CODER_AGENT_SUBSYSTEM=exectrace",
				// Don't include the wildcards.
			}, expectedEnvs...))
		)

		ctx, cmd := clitest.New(t, "docker",
			"docker",
			"--image=ubuntu",
			"--username=root",
			"--agent-token=hi",
			fmt.Sprintf("--envs=%s", strings.Join(cntEnvs, ",")),
		)

		ctx = xunix.WithEnvironFn(ctx, func() []string { return osEnvs })

		client := clitest.DockerClient(t, ctx)
		var called bool
		client.ContainerCreateFn = func(_ context.Context, config *container.Config, _ *container.HostConfig, _ *network.NetworkingConfig, _ *v1.Platform, containerName string) (container.CreateResponse, error) {
			if containerName == cli.InnerContainerName {
				called = true
				require.ElementsMatch(t, expectedEnvs, config.Env)
			}
			return container.CreateResponse{}, nil
		}

		err := cmd.ExecuteContext(ctx)
		require.NoError(t, err)
		require.True(t, called, "create function was not called")
	})

	// Test that we parse mounts correctly.
	t.Run("Mounts", func(t *testing.T) {
		t.Parallel()

		var (
			userMounts     = []string{"/home/coder:/home/coder", "/etc/hosts:/etc/hosts:ro", "/etc/hostname:/idc/where:ro", "/usr/src:/a/b/c"}
			expectedMounts = append([]string{"/var/lib/coder/docker:/var/lib/docker", "/var/lib/coder/containers:/var/lib/containers"}, userMounts...)
		)
		ctx, cmd := clitest.New(t, "docker",
			"docker",
			"--image=ubuntu",
			"--username=root",
			"--agent-token=hi",
			fmt.Sprintf("--mounts=%s", strings.Join(userMounts, ",")),
		)

		var (
			client = clitest.DockerClient(t, ctx)
			fs     = clitest.FS(ctx)
		)

		for _, mount := range userMounts {
			src := strings.Split(mount, ":")[0]

			err := afero.WriteFile(fs, src, []byte("hi"), 0o777)
			require.NoError(t, err)
		}

		// Set the exec response from inspecting the image to some ID
		// greater than 0.
		client.ContainerExecAttachFn = func(_ context.Context, _ string, _ container.ExecAttachOptions) (dockertypes.HijackedResponse, error) {
			return dockertypes.HijackedResponse{
				Reader: bufio.NewReader(strings.NewReader("root:x:1001:1001:root:/root:/bin/bash")),
				Conn:   &net.IPConn{},
			}, nil
		}

		var called bool
		client.ContainerCreateFn = func(_ context.Context, _ *container.Config, hostConfig *container.HostConfig, _ *network.NetworkingConfig, _ *v1.Platform, containerName string) (container.CreateResponse, error) {
			if containerName == cli.InnerContainerName {
				called = true
				require.Equal(t, expectedMounts, hostConfig.Binds)
			}

			return container.CreateResponse{}, nil
		}

		err := cmd.ExecuteContext(ctx)
		require.NoError(t, err)
		require.True(t, called, "container create fn not called")

		fi, err := fs.Stat("/home/coder")
		require.NoError(t, err)
		require.Equal(t, os.FileMode(0o755), fi.Mode().Perm())
		// Check that we're calling chown and shifting the ID.
		owner, ok := fs.GetFileOwner("/home/coder")
		require.True(t, ok)
		require.Equal(t, cli.UserNamespaceOffset+1001, owner.UID)
		require.Equal(t, cli.UserNamespaceOffset+1001, owner.GID)
	})

	// Test that we remount /sys once we pull the image so that
	// sysbox can use it properly.
	t.Run("RemountSysfs", func(t *testing.T) {
		t.Parallel()

		ctx, cmd := clitest.New(t, "docker",
			"--image=ubuntu",
			"--username=root",
			"--agent-token=hi",
		)

		mounter := clitest.Mounter(ctx)

		err := cmd.ExecuteContext(ctx)
		require.NoError(t, err)

		actions := mounter.GetLog()
		require.Len(t, actions, 1)
		action := actions[0]
		require.Equal(t, "mount", action.Action)
		require.Equal(t, "", action.FSType)
		require.Equal(t, "/sys", action.Source)
		require.Equal(t, "/sys", action.Target)
	})

	// Test that devices are created and passed through to the docker
	// daemon.
	t.Run("Devices", func(t *testing.T) {
		t.Parallel()

		ctx, cmd := clitest.New(t, "docker",
			"docker",
			"--image=ubuntu",
			"--username=root",
			"--agent-token=hi",
			"--add-tun",
			"--add-fuse",
		)

		var (
			client          = clitest.DockerClient(t, ctx)
			fs              = clitest.FS(ctx)
			expectedDevices = []container.DeviceMapping{
				{
					PathOnHost:        cli.OuterTUNPath,
					PathInContainer:   cli.InnerTUNPath,
					CgroupPermissions: "rwm",
				},
				{
					PathOnHost:        cli.OuterFUSEPath,
					PathInContainer:   cli.InnerFUSEPath,
					CgroupPermissions: "rwm",
				},
			}
		)

		var called bool
		client.ContainerCreateFn = func(_ context.Context, _ *container.Config, hostConfig *container.HostConfig, _ *network.NetworkingConfig, _ *v1.Platform, containerName string) (container.CreateResponse, error) {
			if containerName == cli.InnerContainerName {
				called = true
				require.Equal(t, expectedDevices, hostConfig.Devices)
			}

			return container.CreateResponse{}, nil
		}

		err := cmd.ExecuteContext(ctx)
		require.NoError(t, err)
		require.True(t, called, "container create fn not called")

		// Check that we're calling chown and shifting the ID to
		// it maps to root of the inner container.
		owner, ok := fs.GetFileOwner(cli.OuterFUSEPath)
		require.True(t, ok)
		require.Equal(t, cli.UserNamespaceOffset, owner.UID)
		require.Equal(t, cli.UserNamespaceOffset, owner.GID)

		owner, ok = fs.GetFileOwner(cli.OuterTUNPath)
		require.True(t, ok)
		require.Equal(t, cli.UserNamespaceOffset, owner.UID)
		require.Equal(t, cli.UserNamespaceOffset, owner.GID)
	})

	// Test that /dev/net/tun is created in the outer container even if
	// --add-tun isn't set, since sysbox-mgr won't start containers without it.
	t.Run("EnsureOuterTUN", func(t *testing.T) {
		t.Parallel()

		ctx, cmd := clitest.New(t, "docker",
			"--image=ubuntu",
			"--username=root",
			"--agent-token=hi",
		)

		fs := clitest.FS(ctx)
		_, err := fs.LStat(cli.InnerTUNPath)
		require.ErrorIs(t, err, os.ErrNotExist)

		err = cmd.ExecuteContext(ctx)
		require.NoError(t, err)

		_, err = fs.LStat(cli.InnerTUNPath)
		require.NoError(t, err)
	})

	// Tests that 'sleep infinity' is used if /sbin/init
	// isn't detected.
	t.Run("NoInit", func(t *testing.T) {
		t.Parallel()

		ctx, cmd := clitest.New(t, "docker",
			"docker",
			"--image=ubuntu",
			"--username=root",
			"--agent-token=hi",
			"--add-tun",
			"--add-fuse",
		)

		var (
			client     = clitest.DockerClient(t, ctx)
			statExecID = "hi"
		)

		client.ContainerExecCreateFn = func(_ context.Context, _ string, config container.ExecOptions) (common.IDResponse, error) {
			if config.Cmd[0] == "stat" {
				return common.IDResponse{
					ID: statExecID,
				}, nil
			}
			return common.IDResponse{}, nil
		}

		// Set the exec response from inspecting the image to some ID
		// greater than 0.
		client.ContainerExecInspectFn = func(_ context.Context, execID string) (container.ExecInspect, error) {
			if execID == statExecID {
				return container.ExecInspect{ExitCode: 1}, nil
			}

			return container.ExecInspect{}, nil
		}

		var called bool
		client.ContainerCreateFn = func(_ context.Context, config *container.Config, _ *container.HostConfig, _ *network.NetworkingConfig, _ *v1.Platform, containerName string) (container.CreateResponse, error) {
			if containerName == cli.InnerContainerName {
				called = true
				require.Equal(t, []string{"sleep", "infinity"}, []string(config.Entrypoint))
			}

			return container.CreateResponse{}, nil
		}

		err := cmd.ExecuteContext(ctx)
		require.NoError(t, err)
		require.True(t, called, "container create fn not called")
	})

	t.Run("DockerAuth", func(t *testing.T) {
		t.Parallel()

		ctx, cmd := clitest.New(t, "docker",
			"--image=us.gcr.io/ubuntu",
			"--username=root",
			"--agent-token=hi",
			fmt.Sprintf("--image-secret=%s", rawDockerAuth),
		)

		raw := []byte(`{"username":"_json_key","password":"{\"type\": \"service_account\", \"project_id\": \"some-test\", \"private_key_id\": \"blahblah\", \"private_key\": \"-----BEGIN PRIVATE KEY-----mykey-----END PRIVATE KEY-----\", \"client_email\": \"test@test.iam.gserviceaccount.com\", \"client_id\": \"123\", \"auth_uri\": \"https://accounts.google.com/o/oauth2/auth\", \"token_uri\": \"https://oauth2.googleapis.com/token\", \"auth_provider_x509_cert_url\": \"https://www.googleapis.com/oauth2/v1/certs\", \"client_x509_cert_url\": \"https://www.googleapis.com/robot/v1/metadata/x509/test.iam.gserviceaccount.com\" }"}`)
		authB64 := base64.URLEncoding.EncodeToString(raw)

		client := clitest.DockerClient(t, ctx)
		client.ImagePullFn = func(_ context.Context, _ string, options image.PullOptions) (io.ReadCloser, error) {
			// Assert that we call the image pull function with the credentials.
			require.Equal(t, authB64, options.RegistryAuth)
			return io.NopCloser(bytes.NewReader(nil)), nil
		}

		err := cmd.ExecuteContext(ctx)
		require.NoError(t, err)
	})

	t.Run("SetsResources", func(t *testing.T) {
		t.Parallel()

		const (
			// 4GB.
			memory = 4 << 30
			cpus   = 6
		)

		ctx, cmd := clitest.New(t, "docker",
			"--image=ubuntu",
			"--username=root",
			"--agent-token=hi",
			fmt.Sprintf("--cpus=%d", cpus),
			fmt.Sprintf("--memory=%d", memory),
		)

		var called bool
		client := clitest.DockerClient(t, ctx)
		client.ContainerCreateFn = func(_ context.Context, _ *container.Config, hostConfig *container.HostConfig, _ *network.NetworkingConfig, _ *v1.Platform, containerName string) (container.CreateResponse, error) {
			if containerName == cli.InnerContainerName {
				called = true
				require.Equal(t, int64(memory), hostConfig.Memory)
				require.Equal(t, int64(cpus*dockerutil.DefaultCPUPeriod), hostConfig.CPUQuota)
				require.Equal(t, int64(dockerutil.DefaultCPUPeriod), hostConfig.CPUPeriod)
			}

			return container.CreateResponse{}, nil
		}

		err := cmd.ExecuteContext(ctx)
		require.NoError(t, err)
		require.True(t, called, "create function was not called for inner container")
	})

	t.Run("GPUNoUsrLibDir", func(t *testing.T) {
		t.Parallel()

		ctx, cmd := clitest.New(t, "docker",
			"--image=ubuntu",
			"--username=root",
			"--agent-token=hi",
			"--add-gpu=true",
		)

		err := cmd.ExecuteContext(ctx)
		require.Error(t, err)
		require.ErrorContains(t, err, fmt.Sprintf("when using GPUs, %q must be specified", cli.EnvUsrLibDir))
	})

	t.Run("GPU", func(t *testing.T) {
		t.Parallel()

		ctx, cmd := clitest.New(t, "docker",
			"--image=ubuntu",
			"--username=root",
			"--agent-token=hi",
			"--add-gpu=true",
			"--usr-lib-dir=/var/coder/usr/lib",
		)

		var (
			mounter = clitest.Mounter(ctx)
			afs     = clitest.FS(ctx)

			procGPUDrivers = []string{
				"/proc/vulkan/foo",
				"/proc/nvidia/bar",
				"/proc/cuda/baz",
			}

			// This path intentionally has a trailing '/' to ensure we are
			// trimming correctly when remapping host-mounted /usr/lib dirs to
			// /usr/lib inside the container.
			usrLibMountpoint = "/var/coder/usr/lib/"
			// expectedUsrLibFiles are files that we expect to be returned as bind mounts.
			expectedUsrLibFiles = []string{
				filepath.Join(usrLibMountpoint, "nvidia", "libglxserver_nvidia.so"),
				filepath.Join(usrLibMountpoint, "libnvidia-ml.so"),
			}
			expectedEnvs = []string{
				"NVIDIA_TEST=1",
				"TEST_NVIDIA=1",
				"nvidia_test=1",
			}
		)

		environ := func() []string {
			return append(
				[]string{
					"LIBGL_TEST=1",
					"VULKAN_TEST=1",
				}, expectedEnvs...)
		}

		ctx = xunix.WithEnvironFn(ctx, environ)

		// Fake all the files.
		for _, file := range append(expectedUsrLibFiles, procGPUDrivers...) {
			_, err := afs.Create(file)
			require.NoError(t, err)
		}

		mounter.MountPoints = []mount.MountPoint{
			{
				Device: "/dev/sda1",
				Path:   "/usr/local/nvidia",
				Opts:   []string{"rw"},
			},
			{
				Device: "/dev/sda2",
				Path:   "/etc/hosts",
			},
			{
				Path: "/dev/nvidia0",
			},
			{
				Path: "/dev/nvidia1",
			},
		}

		for _, driver := range procGPUDrivers {
			mounter.MountPoints = append(mounter.MountPoints, mount.MountPoint{
				Path: driver,
			})
		}

		_, err := afs.Create("/usr/local/nvidia")
		require.NoError(t, err)

		unmounts := []string{}
		mounter.UnmountFunc = func(path string) error {
			unmounts = append(unmounts, path)
			return nil
		}

		var called bool
		client := clitest.DockerClient(t, ctx)
		client.ContainerCreateFn = func(_ context.Context, config *container.Config, hostConfig *container.HostConfig, _ *network.NetworkingConfig, _ *v1.Platform, containerName string) (container.CreateResponse, error) {
			if containerName == cli.InnerContainerName {
				called = true
				// Test that '/dev' mounts are passed as devices.
				require.Contains(t, hostConfig.Devices, container.DeviceMapping{
					PathOnHost:        "/dev/nvidia0",
					PathInContainer:   "/dev/nvidia0",
					CgroupPermissions: "rwm",
				})
				require.Contains(t, hostConfig.Devices, container.DeviceMapping{
					PathOnHost:        "/dev/nvidia1",
					PathInContainer:   "/dev/nvidia1",
					CgroupPermissions: "rwm",
				})

				// Test that the mountpoint that we provided that is not under
				// '/dev' is passed as a bind mount.
				require.Contains(t, hostConfig.Binds, fmt.Sprintf("%s:%s", "/usr/local/nvidia", "/usr/local/nvidia"))

				// Test that host /usr/lib bind mounts were passed through as read-only.
				for _, file := range expectedUsrLibFiles {
					require.Contains(t, hostConfig.Binds, fmt.Sprintf("%s:%s:ro",
						file,
						strings.ReplaceAll(file, usrLibMountpoint, "/usr/lib/"),
					))
				}

				// Test that we captured the GPU-related env vars.
				for _, env := range expectedEnvs {
					require.Contains(t, config.Env, env)
				}
			}

			return container.CreateResponse{}, nil
		}

		err = cmd.ExecuteContext(ctx)
		require.NoError(t, err)
		require.True(t, called, "create function was not called for inner container")
		// Assert that we unmounted /proc GPU drivers.
		for _, driver := range procGPUDrivers {
			require.Contains(t, unmounts, driver)
		}
	})

	t.Run("Hostname", func(t *testing.T) {
		t.Parallel()

		ctx, cmd := clitest.New(t, "docker",
			"--image=ubuntu",
			"--username=root",
			"--agent-token=hi",
			"--hostname=hello-world",
		)

		var called bool
		client := clitest.DockerClient(t, ctx)
		client.ContainerCreateFn = func(_ context.Context, config *container.Config, _ *container.HostConfig, _ *network.NetworkingConfig, _ *v1.Platform, containerName string) (container.CreateResponse, error) {
			if containerName == cli.InnerContainerName {
				called = true
				require.Equal(t, "hello-world", config.Hostname)
			}

			return container.CreateResponse{}, nil
		}

		err := cmd.ExecuteContext(ctx)
		require.NoError(t, err)
		require.True(t, called, "container create not called")
	})

	t.Run("DisableIDMappedMounts", func(t *testing.T) {
		t.Parallel()

		ctx, cmd := clitest.New(t, "docker",
			"--image=ubuntu",
			"--username=root",
			"--agent-token=hi",
			"--disable-idmapped-mount",
		)

		called := make(chan struct{})
		execer := clitest.Execer(ctx)
		execer.AddCommands(&xunixfake.FakeCmd{
			FakeCmd: &testingexec.FakeCmd{
				Argv: []string{
					"sysbox-mgr",
					"--disable-idmapped-mount",
				},
			},
			WaitFn: func() error { close(called); select {} }, //nolint:revive
		})

		err := cmd.ExecuteContext(ctx)
		<-called
		require.NoError(t, err)
		execer.AssertCommandsCalled(t)
	})
}

func TestWrapDockerdCmd(t *testing.T) {
	t.Parallel()

	dargs := []string{"--debug", "--mtu=1500"}
	cmd, args := cli.WrapDockerdCmd(dargs)

	// The wrapper invokes `unshare`, exec'ing through `/bin/sh -c <script>`
	// and finally exec'ing dockerd. /proc/<pid>/cmdline ends up as "dockerd",
	// which is what background.Process tracking should compare against.
	require.Equal(t, "unshare", cmd)
	require.Equal(t, "dockerd", cli.DockerdBinName)

	// Argv prefix: --cgroup /bin/sh -c <script> dockerd <dargs...>
	require.GreaterOrEqual(t, len(args), 6, "args=%v", args)
	require.Equal(t, "--cgroup", args[0])
	require.Equal(t, "/bin/sh", args[1])
	require.Equal(t, "-c", args[2])
	require.Equal(t, cli.DockerdBinName, args[4])
	require.Equal(t, dargs, args[5:])

	// The shell script should:
	//  - prepend the envbox_max_attempts value (so the embedded script can
	//    reference it as a variable)
	//  - guard the v2-only block on cgroup.controllers existing
	//  - only remount when /sys/fs/cgroup is still rooted at a nested path
	//  - delegate via /init + subtree_control only after establishing the
	//    correct cgroup mount root
	//  - bound the retry loop against envbox_max_attempts
	//  - exec into dockerd
	script := args[3]
	require.Contains(t, script, fmt.Sprintf("envbox_max_attempts=%d", cli.DockerdSubtreeControlMaxAttempts))
	require.Contains(t, script, "[ -f /sys/fs/cgroup/cgroup.controllers ]")
	require.Contains(t, script, `get_cgroup_mount_root() {`)
	require.Contains(t, script, `$5 == "/sys/fs/cgroup" { root[$1] = $4; isparent[$2] = 1 }`)
	require.Contains(t, script, `END { for (id in root) if (!(id in isparent)) print root[id] }`)
	require.Contains(t, script, `if [ "$(get_cgroup_mount_root)" != "/" ]; then`)
	require.Contains(t, script, "if ! umount /sys/fs/cgroup")
	require.Contains(t, script, "umount -l /sys/fs/cgroup")
	require.Contains(t, script, "falling back to the original cgroup namespace")
	require.Contains(t, script, `exec nsenter --target "$PPID" --cgroup -- "$0" "$@"`)
	require.Contains(t, script, "mount -t cgroup2 cgroup /sys/fs/cgroup")
	require.Contains(t, script, "inner container cgroup attribution may be incorrect")
	require.Contains(t, script, "mkdir -p /sys/fs/cgroup/init")
	require.Contains(t, script, "/sys/fs/cgroup/cgroup.subtree_control")
	require.Contains(t, script, `ge "$envbox_max_attempts" ]`)
	require.Contains(t, script, `exec "$0" "$@"`)
}

// rawDockerAuth is sample input for a kubernetes secret to a gcr.io private
// registry.
const rawDockerAuth = `{"auths":{"us.gcr.io":{"username":"_json_key","password":"{\"type\": \"service_account\", \"project_id\": \"some-test\", \"private_key_id\": \"blahblah\", \"private_key\": \"-----BEGIN PRIVATE KEY-----mykey-----END PRIVATE KEY-----\", \"client_email\": \"test@test.iam.gserviceaccount.com\", \"client_id\": \"123\", \"auth_uri\": \"https://accounts.google.com/o/oauth2/auth\", \"token_uri\": \"https://oauth2.googleapis.com/token\", \"auth_provider_x509_cert_url\": \"https://www.googleapis.com/oauth2/v1/certs\", \"client_x509_cert_url\": \"https://www.googleapis.com/robot/v1/metadata/x509/test.iam.gserviceaccount.com\" }","email":"test@test.iam.gserviceaccount.com","auth":"X2pzb25fa2V5OnsKCgkidHlwZSI6ICJzZXJ2aWNlX2FjY291bnQiLAoJInByb2plY3RfaWQiOiAic29tZS10ZXN0IiwKCSJwcml2YXRlX2tleV9pZCI6ICJibGFoYmxhaCIsCgkicHJpdmF0ZV9rZXkiOiAiLS0tLS1CRUdJTiBQUklWQVRFIEtFWS0tLS0tCm15a2V5LS0tLS1FTkQgUFJJVkFURSBLRVktLS0tLQoiLAoJImNsaWVudF9lbWFpbCI6ICJ0ZXN0QHRlc3QuaWFtLmdzZXJ2aWNlYWNjb3VudC5jb20iLAoJImNsaWVudF9pZCI6ICIxMjMiLAoJImF1dGhfdXJpIjogImh0dHBzOi8vYWNjb3VudHMuZ29vZ2xlLmNvbS9vL29hdXRoMi9hdXRoIiwKCSJ0b2tlbl91cmkiOiAiaHR0cHM6Ly9vYXV0aDIuZ29vZ2xlYXBpcy5jb20vdG9rZW4iLAoJImF1dGhfcHJvdmlkZXJfeDUwOV9jZXJ0X3VybCI6ICJodHRwczovL3d3dy5nb29nbGVhcGlzLmNvbS9vYXV0aDIvdjEvY2VydHMiLAoJImNsaWVudF94NTA5X2NlcnRfdXJsIjogImh0dHBzOi8vd3d3Lmdvb2dsZWFwaXMuY29tL3JvYm90L3YxL21ldGFkYXRhL3g1MDkvdGVzdC5pYW0uZ3NlcnZpY2VhY2NvdW50LmNvbSIKfQo="}}}`
