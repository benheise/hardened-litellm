# Replays recorded API calls against Proxmox's own permission checks, and tries what must be refused.
use strict; use warnings; use JSON; no warnings qw(redefine once);
use PVE::RPCEnvironment; use PVE::AccessControl; use PVE::QemuServer; use PVE::API2::Qemu; use PVE::API2::Cluster; use PVE::API2::Pool; use PVE::API2::LXC; use PVE::API2::Tasks; use PVE::Storage;
use PVE::API2::Storage::Content; use PVE::API2::AccessControl; use PVE::API2::ACL; use PVE::API2::Nodes;
sub slurp{local $/;open my $f,'<',$_[0] or die;<$f>}
*PVE::Cluster::cfs_update=sub{};
my $e=PVE::RPCEnvironment->init('cli');$e->{user_cfg}=PVE::AccessControl::parse_user_config('user.cfg',slurp('/t/user.cfg'));$e->{aclcache}={};$e->{aclversion}=1;
my $u='opencode@pve!lab';
# The checks on single settings are private to Qemu.pm: take their source.
my $src=slurp('/usr/share/perl5/PVE/API2/Qemu.pm');
my ($a)=$src=~/(^my \$cpuoptions = \{.*?^my \$check_vm_modify_config_perm = sub \{.*?^\};)/ms or die "source";
our $modify; eval "package PVE::API2::Qemu; $a; \$main::modify=\$check_vm_modify_config_perm; 1" or die $@;
my ($b)=$src=~/(^my \$check_storage_access_clone = sub \{.*?^\};)/ms or die; our $clone; eval "package PVE::API2::Qemu; $b; \$main::clone=\$check_storage_access_clone; 1" or die $@;
my $sc={ids=>{'local-lvm'=>{type=>'lvmthin',content=>{images=>1},shared=>0},local=>{type=>'dir',path=>'/var/lib/vz',content=>{iso=>1}}}};
sub call{my($m,$p,$q)=@_; my %a=(%$q);
  my ($h,$info)=(undef,undef); my $r={}; (my $pp=$p)=~s{^/}{}; $pp=~s{/$}{};
  if($pp=~m{^nodes/([^/]+)/qemu(?:/(.*))?$}){($h,$info)=PVE::API2::Qemu->find_handler($m,$2//'',$r);$r->{node}=$1}
  elsif($pp=~m{^nodes/([^/]+)/lxc(?:/(.*))?$}){($h,$info)=PVE::API2::LXC->find_handler($m,$2//'',$r);$r->{node}=$1}
  elsif($pp=~m{^nodes/([^/]+)/tasks/(.*)$}){($h,$info)=PVE::API2::Tasks->find_handler($m,$2,$r)}
  elsif($pp=~m{^nodes/([^/]+)/storage/([^/]+)/content(?:/(.*))?$}){($h,$info)=PVE::API2::Storage::Content->find_handler($m,$3//'',$r);$r->{storage}=$2;$r->{node}=$1}
  elsif($pp=~m{^nodes/([^/]+)/(.*)$}){($h,$info)=PVE::API2::Nodes::Nodeinfo->find_handler($m,$2,$r);$r->{node}=$1}
  elsif($pp=~m{^cluster/(.*)}){($h,$info)=PVE::API2::Cluster->find_handler($m,$1,$r)}
  elsif($pp=~m{^pools/?(.*)}){($h,$info)=PVE::API2::Pool->find_handler($m,$1,$r)}
  elsif($pp=~m{^access/(.*)}){($h,$info)=PVE::API2::AccessControl->find_handler($m,$1,$r)}
  elsif($pp eq 'version'){return 'ok'}
  die "no handler for $m $p\n" if !$info; my %u=(%a,%$r);
  $e->check_api2_permissions($info->{permissions},$u,\%u);
  my $n=$info->{name};
  if($n=~/^update_vm|^create_vm/){ my $v=$u{vmid}; my $pool=$u{pool}; my %c=%a; my @d=split/,/,delete($c{delete})//''; delete @c{qw(background_delay vmid pool node)};
    if($n=~/^create/){$e->check($u,"/pool/$pool",['VM.Allocate']) if $pool; $e->check($u,"/vms/$v",['VM.Allocate']) if !$pool}
    $modify->($e,$u,$v,$pool,[@d,keys %c]); PVE::QemuServer::check_bridge_access($e,$u,\%c);
    for my $o(@d){ $e->check_vm_perm($u,$v,undef,[$o=~/^ide2/?'VM.Config.CDROM':'VM.Config.Disk']) if PVE::QemuServer::is_valid_drivename($o)}
    for my $o(grep{PVE::QemuServer::is_valid_drivename($_)}keys %c){ my $d=PVE::QemuServer::parse_drive($o,$c{$o}); my $vol=$d->{file};
      if($vol=~/^[^:]+:cloudinit$/){$e->check_vm_perm($u,$v,$pool,['VM.Config.Cloudinit','VM.Config.CDROM'],1);$e->check($u,"/storage/local-lvm",['Datastore.AllocateSpace'])}
      elsif($vol=~/^([^:]+):[\d.]+$/){$e->check_vm_perm($u,$v,$pool,['VM.Config.Disk']);$e->check($u,"/storage/$1",['Datastore.AllocateSpace'])}
      else{$e->check_vm_perm($u,$v,$pool,['VM.Config.Disk']); my($own)=$vol=~/vm-(\d+)-/; if($own&&$own!=$v){$e->check($u,"/vms/$own",['VM.Config.Disk'])} die "arbitrary path\n" if $vol=~m{^/}}}
  }
  if($n eq 'clone_vm'){ my $c={scsi0=>'local-lvm:base-9000-disk-0',ide2=>'local-lvm:vm-9000-cloudinit,media=cdrom',net0=>'virtio,bridge=lab0'}; $clone->($e,$u,$sc,$c,$u{storage}); }
  return 'ok';}
# lab0 is a vnet in zone oclab; tell Proxmox's code so.
*PVE::GuestHelpers::check_vnet_access=sub{my($r,$w,$br,$t)=@_; $r->check_sdn_bridge($w,$br eq 'lab0'?'oclab':'localnetwork',$br,['SDN.Use'])};
my $bad=0; my %seen;
for my $l(split/\n/,slurp('/t/calls.log')){my($m,$p,$q)=@{decode_json($l)}; my $r=eval{call($m,$p,$q)}//"REFUSED $@"; chomp $r; (my $s=$p)=~s/UPID[^\/]*/UPID/; next if $seen{"$m $s $r"}++; $bad++ if $r ne 'ok'; print "$r  $m $s\n"}
print "--- must be refused\n"; my $Q='/nodes/pve/qemu';
for my $c(
 ["network card of a lab VM",'POST',"$Q/5010/config",{net1=>'virtio'}],["the same, on the home network",'POST',"$Q/5010/config",{net0=>'virtio,bridge=vmbr0'}],["remove the network card",'POST',"$Q/5010/config",{delete=>'net0'}],
 ["new VM with a card without bridge",'POST',$Q,{vmid=>5050,pool=>'opencode-lab',net0=>'virtio'}],["new VM outside the pool",'POST',$Q,{vmid=>5050}],
 ["QEMU arguments",'POST',"$Q/5010/config",{args=>'-x'}],["hook script",'POST',"$Q/5010/config",{hookscript=>'local:snippets/x'}],["start order",'POST',"$Q/5010/config",{startup=>'order=1'}],
 ["disk of another VM",'POST',"$Q/5010/config",{scsi1=>'local-lvm:vm-100-disk-0'}],["disk of the OpenCode VM",'POST',"$Q/5010/config",{scsi1=>'local-lvm:vm-900-disk-0'}],["the server's disk",'POST',"$Q/5010/config",{scsi1=>'/dev/sda'}],["disk on other storage",'POST',"$Q/5010/config",{scsi1=>'local:10'}],
 ["change the OpenCode VM",'POST',"$Q/900/config",{memory=>1}],["stop the OpenCode VM",'POST',"$Q/900/status/stop",{}],["delete another VM",'DELETE',"$Q/100",{}],["read another VM",'GET',"$Q/100/config",{}],["clone another VM",'POST',"$Q/100/clone",{newid=>5051,pool=>'opencode-lab'}],
 ["change the template",'POST',"$Q/9000/config",{memory=>1}],["delete the template",'DELETE',"$Q/9000",{}],["clone out of the pool",'POST',"$Q/9000/clone",{newid=>5051}],
 ["upload to storage",'POST','/nodes/pve/storage/local-lvm/upload',{content=>'iso'}],["shell on the server",'POST','/nodes/pve/termproxy',{}],["restart the server",'POST','/nodes/pve/status',{command=>'reboot'}],
 ["change permissions",'PUT','/access/acl',{path=>'/',roles=>'Administrator'}],["new token",'POST','/access/users/opencode@pve/token/x',{}],["change a role",'PUT','/access/roles/OpenCodeLab',{}],["change the pool",'PUT','/pools/opencode-lab',{vms=>'100'}],
){my($w,@a)=@$c;my $r=eval{call(@a)};my $x=$@;$x=~s/\n.*//s;if($r){$bad++;print "ALLOWED  $w\n"}else{print(($x=~/^no handler/?do{$bad++;'UNCLEAR'}:'refused')."  $w  ($x)\n")}}
print $bad?"$bad WRONG\n":"ALL AS EXPECTED\n";
