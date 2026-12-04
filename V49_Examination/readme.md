# Examination - Nordvik Fastigheter AB, hyresgästportal i AWS (V49)

Repository: https://github.com/03timnor/AWS_MOV25

*Tim Noreliusson Lingestedt, 2026-12-04*

Examinationen går ut på att bygga en driftsäker och kostnadseffektiv hyresgästportal (WordPress) för Nordvik Fastigheter AB i AWS. Portalen ska klara normal last och toppen vid månadsskiftet, tåla bortfall av en server eller en hel tillgänglighetszon, säkerhetskopieras i 30 dagar utanför servrarna, larma driften vid hög CPU, minne och disk, hålla sig inom 120 USD/månad och lagra all data i Sverige.

För att uppnå Väl Godkänt nivå ska miljön byggas huvudsakligen som kod (IaC, parametriserad och återskapbar), med en genomtänkt IAM-design med flera roller, skydd i flera lager (defense in depth) och automation.

## *__1. CloudFormation-mallar, script och workflows (Kod)__*

### *__V49_00-foundation.yaml__*

```yaml
AWSTemplateFormatVersion: "2010-09-09"
Description: >-
  Nordvik Fastigheter AB - tenant portal. Stack 00 (foundation):
  operations alert topic and an optional CloudTrail audit trail.
  (The cost budget is in V49_08-budget.yaml, deployed to us-east-1 where AWS Budgets is available in CloudFormation.)

Parameters:
  ProjectName:
    Type: String
    Default: nordvik
    AllowedPattern: "^[a-z][a-z0-9-]{1,20}$"
    Description: Company prefix used in all resource names (company-purpose pattern).
  AlertEmail:
    Type: String
    AllowedPattern: "^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$"
    Description: Operations e-mail that receives alarms (own address during the lab).
  BucketSuffix:
    Type: String
    Default: 03timnor-01
    AllowedPattern: "^[a-z0-9-]{3,30}$"
    Description: Username + sequence number that makes S3 bucket names globally unique.
  EnableCloudTrail:
    Type: String
    Default: "true"
    AllowedValues: ["true", "false"]
    Description: Create a CloudTrail trail (the first management-event trail per region is free).

Conditions:
  CreateTrail: !Equals [!Ref EnableCloudTrail, "true"]

Resources:
  # ---------------------------------------------------------------------------
  # Alerting - every alarm in every stack publishes to this topic
  # ---------------------------------------------------------------------------
  OpsAlertTopic:
    Type: AWS::SNS::Topic
    Properties:
      TopicName: !Sub ${ProjectName}-ops-alerts
      DisplayName: Nordvik operations alerts
      Subscription:
        - Protocol: email
          Endpoint: !Ref AlertEmail
      Tags:
        - { Key: Project, Value: !Ref ProjectName }

  OpsAlertTopicPolicy:
    Type: AWS::SNS::TopicPolicy
    Properties:
      Topics: [!Ref OpsAlertTopic]
      PolicyDocument:
        Version: "2012-10-17"
        Statement:
          - Sid: AllowCloudWatchAndEventBridge
            Effect: Allow
            Principal:
              Service: [cloudwatch.amazonaws.com, events.amazonaws.com]
            Action: sns:Publish
            Resource: !Ref OpsAlertTopic
            Condition:
              StringEquals:
                aws:SourceAccount: !Ref AWS::AccountId
          - Sid: DenyInsecureTransport
            Effect: Deny
            Principal: "*"
            Action: sns:Publish
            Resource: !Ref OpsAlertTopic
            Condition:
              Bool:
                aws:SecureTransport: "false"

  # ---------------------------------------------------------------------------
  # Audit trail - who did what in the account (read by IT operations and consultant)
  # ---------------------------------------------------------------------------
  TrailBucket:
    Type: AWS::S3::Bucket
    Condition: CreateTrail
    DeletionPolicy: Retain          # emptied and removed by scripts/V49_destroy.sh after the trail is gone
    UpdateReplacePolicy: Retain
    Properties:
      BucketName: !Sub ${ProjectName}-cloudtrail-${BucketSuffix}
      PublicAccessBlockConfiguration:
        BlockPublicAcls: true
        BlockPublicPolicy: true
        IgnorePublicAcls: true
        RestrictPublicBuckets: true
      OwnershipControls:
        Rules:
          - ObjectOwnership: BucketOwnerEnforced
      BucketEncryption:
        ServerSideEncryptionConfiguration:
          - ServerSideEncryptionByDefault:
              SSEAlgorithm: AES256
      LifecycleConfiguration:
        Rules:
          - Id: expire-audit-logs
            Status: Enabled
            ExpirationInDays: 90
      Tags:
        - { Key: Project, Value: !Ref ProjectName }

  TrailBucketPolicy:
    Type: AWS::S3::BucketPolicy
    Condition: CreateTrail
    Properties:
      Bucket: !Ref TrailBucket
      PolicyDocument:
        Version: "2012-10-17"
        Statement:
          - Sid: CloudTrailAclCheck
            Effect: Allow
            Principal: { Service: cloudtrail.amazonaws.com }
            Action: s3:GetBucketAcl
            Resource: !GetAtt TrailBucket.Arn
            Condition:
              StringEquals:
                aws:SourceArn: !Sub arn:${AWS::Partition}:cloudtrail:${AWS::Region}:${AWS::AccountId}:trail/${ProjectName}-trail
          - Sid: CloudTrailWrite
            Effect: Allow
            Principal: { Service: cloudtrail.amazonaws.com }
            Action: s3:PutObject
            Resource: !Sub ${TrailBucket.Arn}/AWSLogs/${AWS::AccountId}/*
            Condition:
              StringEquals:
                s3:x-amz-acl: bucket-owner-full-control
                aws:SourceArn: !Sub arn:${AWS::Partition}:cloudtrail:${AWS::Region}:${AWS::AccountId}:trail/${ProjectName}-trail
          - Sid: DenyInsecureTransport
            Effect: Deny
            Principal: "*"
            Action: s3:*
            Resource:
              - !GetAtt TrailBucket.Arn
              - !Sub ${TrailBucket.Arn}/*
            Condition:
              Bool:
                aws:SecureTransport: "false"

  Trail:
    Type: AWS::CloudTrail::Trail
    Condition: CreateTrail
    DependsOn: TrailBucketPolicy
    Properties:
      TrailName: !Sub ${ProjectName}-trail
      S3BucketName: !Ref TrailBucket
      IsLogging: true
      IsMultiRegionTrail: true
      IncludeGlobalServiceEvents: true
      EnableLogFileValidation: true
      Tags:
        - { Key: Project, Value: !Ref ProjectName }

Outputs:
  OpsAlertTopicArn:
    Value: !Ref OpsAlertTopic
    Export: { Name: !Sub "${ProjectName}-OpsAlertTopicArn" }
  TrailBucketName:
    Condition: CreateTrail
    Value: !Ref TrailBucket
    Export: { Name: !Sub "${ProjectName}-TrailBucketName" }
```

### *__V49_01-network.yaml__*

```yaml
AWSTemplateFormatVersion: "2010-09-09"
Description: >-
  Nordvik Fastigheter AB - tenant portal. Stack 01 (network):
  VPC across two Availability Zones with public, private application and private data tiers,
  network ACLs per tier, low-cost NAT (instance or gateway), S3 gateway endpoint and VPC flow logs.

Parameters:
  ProjectName:
    Type: String
    Default: nordvik
  VpcCidr:
    Type: String
    Default: 10.0.0.0/16
  PublicSubnetACidr:
    Type: String
    Default: 10.0.0.0/24
  PublicSubnetBCidr:
    Type: String
    Default: 10.0.1.0/24
  AppSubnetACidr:
    Type: String
    Default: 10.0.10.0/24
  AppSubnetBCidr:
    Type: String
    Default: 10.0.11.0/24
  DataSubnetACidr:
    Type: String
    Default: 10.0.20.0/24
  DataSubnetBCidr:
    Type: String
    Default: 10.0.21.0/24
  NatType:
    Type: String
    Default: Instance
    AllowedValues: [Instance, Gateway]
    Description: >-
      Instance = small NAT instance (about 3 USD/month, keeps the budget).
      Gateway = managed NAT Gateway (about 35 USD/month + data, higher availability for outbound traffic).
  NatInstanceType:
    Type: String
    Default: t4g.micro
    Description: >-
      Graviton (arm64) type for the NAT instance. t4g.micro is Free Tier eligible, which is
      required on AWS Free plan accounts (t4g.nano is cheaper but not allowed there).
  NatAmiId:
    Type: AWS::SSM::Parameter::Value<AWS::EC2::Image::Id>
    Default: /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-arm64
    Description: Amazon Linux 2023 arm64 AMI for the NAT instance (resolved at every deploy).
  FlowLogTrafficType:
    Type: String
    Default: REJECT
    AllowedValues: [REJECT, ALL, NONE]
    Description: REJECT keeps log volume (and cost) low and still shows blocked attempts. NONE disables flow logs.
  LogRetentionDays:
    Type: Number
    Default: 30

Conditions:
  UseNatInstance: !Equals [!Ref NatType, Instance]
  UseNatGateway: !Equals [!Ref NatType, Gateway]
  EnableFlowLogs: !Not [!Equals [!Ref FlowLogTrafficType, NONE]]

Resources:
  # ---------------------------------------------------------------------------
  # VPC and Internet Gateway
  # ---------------------------------------------------------------------------
  Vpc:
    Type: AWS::EC2::VPC
    Properties:
      CidrBlock: !Ref VpcCidr
      EnableDnsSupport: true
      EnableDnsHostnames: true
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-vpc" }
        - { Key: Project, Value: !Ref ProjectName }

  InternetGateway:
    Type: AWS::EC2::InternetGateway
    Properties:
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-igw" }

  InternetGatewayAttachment:
    Type: AWS::EC2::VPCGatewayAttachment
    Properties:
      VpcId: !Ref Vpc
      InternetGatewayId: !Ref InternetGateway

  # ---------------------------------------------------------------------------
  # Subnets - three tiers in two Availability Zones
  # ---------------------------------------------------------------------------
  PublicSubnetA:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      CidrBlock: !Ref PublicSubnetACidr
      AvailabilityZone: !Select [0, !GetAZs ""]
      MapPublicIpOnLaunch: false
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-public-a" }
        - { Key: Tier, Value: public }

  PublicSubnetB:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      CidrBlock: !Ref PublicSubnetBCidr
      AvailabilityZone: !Select [1, !GetAZs ""]
      MapPublicIpOnLaunch: false
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-public-b" }
        - { Key: Tier, Value: public }

  AppSubnetA:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      CidrBlock: !Ref AppSubnetACidr
      AvailabilityZone: !Select [0, !GetAZs ""]
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-app-a" }
        - { Key: Tier, Value: app }

  AppSubnetB:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      CidrBlock: !Ref AppSubnetBCidr
      AvailabilityZone: !Select [1, !GetAZs ""]
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-app-b" }
        - { Key: Tier, Value: app }

  DataSubnetA:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      CidrBlock: !Ref DataSubnetACidr
      AvailabilityZone: !Select [0, !GetAZs ""]
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-data-a" }
        - { Key: Tier, Value: data }

  DataSubnetB:
    Type: AWS::EC2::Subnet
    Properties:
      VpcId: !Ref Vpc
      CidrBlock: !Ref DataSubnetBCidr
      AvailabilityZone: !Select [1, !GetAZs ""]
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-data-b" }
        - { Key: Tier, Value: data }

  # ---------------------------------------------------------------------------
  # Route tables
  #   public -> Internet Gateway
  #   app    -> NAT (outbound only: patches, WordPress, AWS APIs) + S3 gateway endpoint
  #   data   -> local VPC only, no route to the internet at all
  # ---------------------------------------------------------------------------
  PublicRouteTable:
    Type: AWS::EC2::RouteTable
    Properties:
      VpcId: !Ref Vpc
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-public-rt" }

  PublicDefaultRoute:
    Type: AWS::EC2::Route
    DependsOn: InternetGatewayAttachment
    Properties:
      RouteTableId: !Ref PublicRouteTable
      DestinationCidrBlock: 0.0.0.0/0
      GatewayId: !Ref InternetGateway

  PublicSubnetARouteTableAssociation:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties:
      SubnetId: !Ref PublicSubnetA
      RouteTableId: !Ref PublicRouteTable

  PublicSubnetBRouteTableAssociation:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties:
      SubnetId: !Ref PublicSubnetB
      RouteTableId: !Ref PublicRouteTable

  AppRouteTable:
    Type: AWS::EC2::RouteTable
    Properties:
      VpcId: !Ref Vpc
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-app-rt" }

  AppDefaultRouteViaNatInstance:
    Type: AWS::EC2::Route
    Condition: UseNatInstance
    Properties:
      RouteTableId: !Ref AppRouteTable
      DestinationCidrBlock: 0.0.0.0/0
      InstanceId: !Ref NatInstance

  AppDefaultRouteViaNatGateway:
    Type: AWS::EC2::Route
    Condition: UseNatGateway
    Properties:
      RouteTableId: !Ref AppRouteTable
      DestinationCidrBlock: 0.0.0.0/0
      NatGatewayId: !Ref NatGateway

  AppSubnetARouteTableAssociation:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties:
      SubnetId: !Ref AppSubnetA
      RouteTableId: !Ref AppRouteTable

  AppSubnetBRouteTableAssociation:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties:
      SubnetId: !Ref AppSubnetB
      RouteTableId: !Ref AppRouteTable

  DataRouteTable:
    Type: AWS::EC2::RouteTable
    Properties:
      VpcId: !Ref Vpc
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-data-rt" }

  DataSubnetARouteTableAssociation:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties:
      SubnetId: !Ref DataSubnetA
      RouteTableId: !Ref DataRouteTable

  DataSubnetBRouteTableAssociation:
    Type: AWS::EC2::SubnetRouteTableAssociation
    Properties:
      SubnetId: !Ref DataSubnetB
      RouteTableId: !Ref DataRouteTable

  # Free gateway endpoint: backups and Amazon Linux package repositories reach S3 without NAT
  S3GatewayEndpoint:
    Type: AWS::EC2::VPCEndpoint
    Properties:
      VpcId: !Ref Vpc
      ServiceName: !Sub com.amazonaws.${AWS::Region}.s3
      VpcEndpointType: Gateway
      RouteTableIds: [!Ref AppRouteTable]

  # ---------------------------------------------------------------------------
  # Network ACLs - stateless second layer behind the security groups
  # ---------------------------------------------------------------------------
  PublicNetworkAcl:
    Type: AWS::EC2::NetworkAcl
    Properties:
      VpcId: !Ref Vpc
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-public-nacl" }

  PublicNaclInHttp:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref PublicNetworkAcl
      RuleNumber: 100
      Protocol: 6
      RuleAction: allow
      CidrBlock: 0.0.0.0/0
      PortRange: { From: 80, To: 80 }

  PublicNaclInHttps:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref PublicNetworkAcl
      RuleNumber: 110
      Protocol: 6
      RuleAction: allow
      CidrBlock: 0.0.0.0/0
      PortRange: { From: 443, To: 443 }

  PublicNaclInEphemeral:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref PublicNetworkAcl
      RuleNumber: 120
      Protocol: 6
      RuleAction: allow
      CidrBlock: 0.0.0.0/0
      PortRange: { From: 1024, To: 65535 }

  PublicNaclInEphemeralUdp:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref PublicNetworkAcl
      RuleNumber: 130
      Protocol: 17
      RuleAction: allow
      CidrBlock: 0.0.0.0/0
      PortRange: { From: 1024, To: 65535 }

  PublicNaclOutAll:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref PublicNetworkAcl
      RuleNumber: 100
      Protocol: -1
      Egress: true
      RuleAction: allow
      CidrBlock: 0.0.0.0/0

  PublicSubnetANaclAssociation:
    Type: AWS::EC2::SubnetNetworkAclAssociation
    Properties:
      SubnetId: !Ref PublicSubnetA
      NetworkAclId: !Ref PublicNetworkAcl

  PublicSubnetBNaclAssociation:
    Type: AWS::EC2::SubnetNetworkAclAssociation
    Properties:
      SubnetId: !Ref PublicSubnetB
      NetworkAclId: !Ref PublicNetworkAcl

  AppNetworkAcl:
    Type: AWS::EC2::NetworkAcl
    Properties:
      VpcId: !Ref Vpc
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-app-nacl" }

  # HTTP from the load balancer (public subnets) only
  AppNaclInHttpFromPublicA:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref AppNetworkAcl
      RuleNumber: 100
      Protocol: 6
      RuleAction: allow
      CidrBlock: !Ref PublicSubnetACidr
      PortRange: { From: 80, To: 80 }

  AppNaclInHttpFromPublicB:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref AppNetworkAcl
      RuleNumber: 101
      Protocol: 6
      RuleAction: allow
      CidrBlock: !Ref PublicSubnetBCidr
      PortRange: { From: 80, To: 80 }

  # Return traffic (NAT, database, EFS, AWS APIs)
  AppNaclInEphemeral:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref AppNetworkAcl
      RuleNumber: 120
      Protocol: 6
      RuleAction: allow
      CidrBlock: 0.0.0.0/0
      PortRange: { From: 1024, To: 65535 }

  AppNaclInEphemeralUdp:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref AppNetworkAcl
      RuleNumber: 130
      Protocol: 17
      RuleAction: allow
      CidrBlock: 0.0.0.0/0
      PortRange: { From: 1024, To: 65535 }

  AppNaclOutAll:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref AppNetworkAcl
      RuleNumber: 100
      Protocol: -1
      Egress: true
      RuleAction: allow
      CidrBlock: 0.0.0.0/0

  AppSubnetANaclAssociation:
    Type: AWS::EC2::SubnetNetworkAclAssociation
    Properties:
      SubnetId: !Ref AppSubnetA
      NetworkAclId: !Ref AppNetworkAcl

  AppSubnetBNaclAssociation:
    Type: AWS::EC2::SubnetNetworkAclAssociation
    Properties:
      SubnetId: !Ref AppSubnetB
      NetworkAclId: !Ref AppNetworkAcl

  # Data tier: only MariaDB (3306) and NFS (2049) from the app subnets, nothing else
  DataNetworkAcl:
    Type: AWS::EC2::NetworkAcl
    Properties:
      VpcId: !Ref Vpc
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-data-nacl" }

  DataNaclInDbFromAppA:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref DataNetworkAcl
      RuleNumber: 100
      Protocol: 6
      RuleAction: allow
      CidrBlock: !Ref AppSubnetACidr
      PortRange: { From: 3306, To: 3306 }

  DataNaclInDbFromAppB:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref DataNetworkAcl
      RuleNumber: 101
      Protocol: 6
      RuleAction: allow
      CidrBlock: !Ref AppSubnetBCidr
      PortRange: { From: 3306, To: 3306 }

  DataNaclInNfsFromAppA:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref DataNetworkAcl
      RuleNumber: 110
      Protocol: 6
      RuleAction: allow
      CidrBlock: !Ref AppSubnetACidr
      PortRange: { From: 2049, To: 2049 }

  DataNaclInNfsFromAppB:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref DataNetworkAcl
      RuleNumber: 111
      Protocol: 6
      RuleAction: allow
      CidrBlock: !Ref AppSubnetBCidr
      PortRange: { From: 2049, To: 2049 }

  DataNaclOutToAppA:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref DataNetworkAcl
      RuleNumber: 100
      Protocol: 6
      Egress: true
      RuleAction: allow
      CidrBlock: !Ref AppSubnetACidr
      PortRange: { From: 1024, To: 65535 }

  DataNaclOutToAppB:
    Type: AWS::EC2::NetworkAclEntry
    Properties:
      NetworkAclId: !Ref DataNetworkAcl
      RuleNumber: 101
      Protocol: 6
      Egress: true
      RuleAction: allow
      CidrBlock: !Ref AppSubnetBCidr
      PortRange: { From: 1024, To: 65535 }

  DataSubnetANaclAssociation:
    Type: AWS::EC2::SubnetNetworkAclAssociation
    Properties:
      SubnetId: !Ref DataSubnetA
      NetworkAclId: !Ref DataNetworkAcl

  DataSubnetBNaclAssociation:
    Type: AWS::EC2::SubnetNetworkAclAssociation
    Properties:
      SubnetId: !Ref DataSubnetB
      NetworkAclId: !Ref DataNetworkAcl

  # ---------------------------------------------------------------------------
  # Outbound internet for the private app tier
  # ---------------------------------------------------------------------------
  NatSecurityGroup:
    Type: AWS::EC2::SecurityGroup
    Condition: UseNatInstance
    Properties:
      GroupName: !Sub ${ProjectName}-nat-sg
      GroupDescription: NAT instance - HTTP/HTTPS from the private app subnets only
      VpcId: !Ref Vpc
      SecurityGroupIngress:
        - { IpProtocol: tcp, FromPort: 80, ToPort: 80, CidrIp: !Ref AppSubnetACidr, Description: HTTP from app-a }
        - { IpProtocol: tcp, FromPort: 80, ToPort: 80, CidrIp: !Ref AppSubnetBCidr, Description: HTTP from app-b }
        - { IpProtocol: tcp, FromPort: 443, ToPort: 443, CidrIp: !Ref AppSubnetACidr, Description: HTTPS from app-a }
        - { IpProtocol: tcp, FromPort: 443, ToPort: 443, CidrIp: !Ref AppSubnetBCidr, Description: HTTPS from app-b }
      SecurityGroupEgress:
        - { IpProtocol: tcp, FromPort: 80, ToPort: 80, CidrIp: 0.0.0.0/0, Description: HTTP to internet }
        - { IpProtocol: tcp, FromPort: 443, ToPort: 443, CidrIp: 0.0.0.0/0, Description: HTTPS to internet }
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-nat-sg" }

  NatInstanceRole:
    Type: AWS::IAM::Role
    Condition: UseNatInstance
    Properties:
      RoleName: !Sub ${ProjectName}-nat-role
      Description: NAT instance - Session Manager access only, no other permissions
      AssumeRolePolicyDocument:
        Version: "2012-10-17"
        Statement:
          - Effect: Allow
            Principal: { Service: ec2.amazonaws.com }
            Action: sts:AssumeRole
      ManagedPolicyArns:
        - !Sub arn:${AWS::Partition}:iam::aws:policy/AmazonSSMManagedInstanceCore

  NatInstanceProfile:
    Type: AWS::IAM::InstanceProfile
    Condition: UseNatInstance
    Properties:
      InstanceProfileName: !Sub ${ProjectName}-nat-profile
      Roles: [!Ref NatInstanceRole]

  NatLaunchTemplate:
    Type: AWS::EC2::LaunchTemplate
    Condition: UseNatInstance
    Properties:
      LaunchTemplateName: !Sub ${ProjectName}-nat-lt
      LaunchTemplateData:
        MetadataOptions:
          HttpTokens: required
          HttpEndpoint: enabled
        BlockDeviceMappings:
          - DeviceName: /dev/xvda
            Ebs: { VolumeSize: 8, VolumeType: gp3, Encrypted: true, DeleteOnTermination: true }

  NatInstance:
    Type: AWS::EC2::Instance
    Condition: UseNatInstance
    Properties:
      ImageId: !Ref NatAmiId
      InstanceType: !Ref NatInstanceType
      IamInstanceProfile: !Ref NatInstanceProfile
      SourceDestCheck: false
      LaunchTemplate:
        LaunchTemplateId: !Ref NatLaunchTemplate
        Version: !GetAtt NatLaunchTemplate.LatestVersionNumber
      NetworkInterfaces:
        - DeviceIndex: "0"
          SubnetId: !Ref PublicSubnetA
          AssociatePublicIpAddress: true
          GroupSet: [!Ref NatSecurityGroup]
      UserData:
        Fn::Base64: |
          #!/bin/bash
          # Turns Amazon Linux 2023 into a NAT instance for the private app subnets.
          set -euxo pipefail
          dnf install -y iptables-services
          echo "net.ipv4.ip_forward = 1" > /etc/sysctl.d/90-nat.conf
          sysctl -p /etc/sysctl.d/90-nat.conf
          IFACE=$(ip route show default | awk '{print $5}' | head -n1)
          iptables -t nat -A POSTROUTING -o "$IFACE" -j MASQUERADE
          iptables -F FORWARD
          service iptables save
          systemctl enable --now iptables
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-nat" }
        - { Key: Project, Value: !Ref ProjectName }
        - { Key: Role, Value: nat }

  # Self-healing: recover the NAT instance automatically if the underlying host fails
  NatInstanceRecoveryAlarm:
    Type: AWS::CloudWatch::Alarm
    Condition: UseNatInstance
    Properties:
      AlarmName: !Sub ${ProjectName}-nat-auto-recover
      AlarmDescription: Recovers the NAT instance when the AWS system status check fails
      Namespace: AWS/EC2
      MetricName: StatusCheckFailed_System
      Dimensions:
        - { Name: InstanceId, Value: !Ref NatInstance }
      Statistic: Maximum
      Period: 60
      EvaluationPeriods: 2
      Threshold: 1
      ComparisonOperator: GreaterThanOrEqualToThreshold
      AlarmActions:
        - !Sub arn:${AWS::Partition}:automate:${AWS::Region}:ec2:recover
        - Fn::ImportValue: !Sub ${ProjectName}-OpsAlertTopicArn

  NatInstanceRebootAlarm:
    Type: AWS::CloudWatch::Alarm
    Condition: UseNatInstance
    Properties:
      AlarmName: !Sub ${ProjectName}-nat-auto-reboot
      AlarmDescription: Reboots the NAT instance when the instance status check fails
      Namespace: AWS/EC2
      MetricName: StatusCheckFailed_Instance
      Dimensions:
        - { Name: InstanceId, Value: !Ref NatInstance }
      Statistic: Maximum
      Period: 60
      EvaluationPeriods: 3
      Threshold: 1
      ComparisonOperator: GreaterThanOrEqualToThreshold
      AlarmActions:
        - !Sub arn:${AWS::Partition}:automate:${AWS::Region}:ec2:reboot
        - Fn::ImportValue: !Sub ${ProjectName}-OpsAlertTopicArn

  NatGatewayEip:
    Type: AWS::EC2::EIP
    Condition: UseNatGateway
    DependsOn: InternetGatewayAttachment
    Properties:
      Domain: vpc
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-nat-eip" }

  NatGateway:
    Type: AWS::EC2::NatGateway
    Condition: UseNatGateway
    Properties:
      AllocationId: !GetAtt NatGatewayEip.AllocationId
      SubnetId: !Ref PublicSubnetA
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-natgw" }

  # ---------------------------------------------------------------------------
  # VPC flow logs - shows rejected traffic (attacks, misconfigured rules)
  # ---------------------------------------------------------------------------
  FlowLogGroup:
    Type: AWS::Logs::LogGroup
    Condition: EnableFlowLogs
    Properties:
      LogGroupName: !Sub /${ProjectName}/vpc/flow-logs
      RetentionInDays: !Ref LogRetentionDays

  FlowLogRole:
    Type: AWS::IAM::Role
    Condition: EnableFlowLogs
    Properties:
      RoleName: !Sub ${ProjectName}-flowlogs-role
      Description: Allows VPC Flow Logs to write to its own log group only
      AssumeRolePolicyDocument:
        Version: "2012-10-17"
        Statement:
          - Effect: Allow
            Principal: { Service: vpc-flow-logs.amazonaws.com }
            Action: sts:AssumeRole
            Condition:
              StringEquals:
                aws:SourceAccount: !Ref AWS::AccountId
      Policies:
        - PolicyName: write-flow-logs
          PolicyDocument:
            Version: "2012-10-17"
            Statement:
              - Effect: Allow
                Action:
                  - logs:CreateLogStream
                  - logs:PutLogEvents
                  - logs:DescribeLogStreams
                Resource: !Sub ${FlowLogGroup.Arn}
              - Effect: Allow
                Action: logs:DescribeLogGroups
                Resource: "*"

  VpcFlowLog:
    Type: AWS::EC2::FlowLog
    Condition: EnableFlowLogs
    Properties:
      ResourceId: !Ref Vpc
      ResourceType: VPC
      TrafficType: !Ref FlowLogTrafficType
      LogDestinationType: cloud-watch-logs
      LogGroupName: !Ref FlowLogGroup
      DeliverLogsPermissionArn: !GetAtt FlowLogRole.Arn
      MaxAggregationInterval: 600
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-vpc-flowlog" }

Outputs:
  VpcId:
    Value: !Ref Vpc
    Export: { Name: !Sub "${ProjectName}-VpcId" }
  VpcCidr:
    Value: !Ref VpcCidr
    Export: { Name: !Sub "${ProjectName}-VpcCidr" }
  PublicSubnetIds:
    Value: !Join [",", [!Ref PublicSubnetA, !Ref PublicSubnetB]]
    Export: { Name: !Sub "${ProjectName}-PublicSubnetIds" }
  AppSubnetIds:
    Value: !Join [",", [!Ref AppSubnetA, !Ref AppSubnetB]]
    Export: { Name: !Sub "${ProjectName}-AppSubnetIds" }
  DataSubnetIds:
    Value: !Join [",", [!Ref DataSubnetA, !Ref DataSubnetB]]
    Export: { Name: !Sub "${ProjectName}-DataSubnetIds" }
  DataSubnetA:
    Value: !Ref DataSubnetA
    Export: { Name: !Sub "${ProjectName}-DataSubnetA" }
  DataSubnetB:
    Value: !Ref DataSubnetB
    Export: { Name: !Sub "${ProjectName}-DataSubnetB" }
  NatInstanceId:
    Condition: UseNatInstance
    Value: !Ref NatInstance
```

### *__V49_02-security.yaml__*

```yaml
AWSTemplateFormatVersion: "2010-09-09"
Description: >-
  Nordvik Fastigheter AB - tenant portal. Stack 02 (security groups):
  chained security groups - internet -> ALB -> web servers -> database / EFS.
  Every tier only accepts traffic from the tier in front of it (defense in depth).

Parameters:
  ProjectName:
    Type: String
    Default: nordvik

Resources:
  AlbSecurityGroup:
    Type: AWS::EC2::SecurityGroup
    Properties:
      GroupName: !Sub ${ProjectName}-alb-sg
      GroupDescription: Application Load Balancer - HTTP/HTTPS from the internet
      VpcId:
        Fn::ImportValue: !Sub ${ProjectName}-VpcId
      SecurityGroupIngress:
        - { IpProtocol: tcp, FromPort: 80, ToPort: 80, CidrIp: 0.0.0.0/0, Description: HTTP from internet }
        - { IpProtocol: tcp, FromPort: 443, ToPort: 443, CidrIp: 0.0.0.0/0, Description: HTTPS from internet }
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-alb-sg" }

  WebSecurityGroup:
    Type: AWS::EC2::SecurityGroup
    Properties:
      GroupName: !Sub ${ProjectName}-web-sg
      GroupDescription: Web servers - HTTP from the ALB only, no SSH (Session Manager is used)
      VpcId:
        Fn::ImportValue: !Sub ${ProjectName}-VpcId
      SecurityGroupIngress:
        - IpProtocol: tcp
          FromPort: 80
          ToPort: 80
          SourceSecurityGroupId: !Ref AlbSecurityGroup
          Description: HTTP from ALB
      SecurityGroupEgress:
        - { IpProtocol: tcp, FromPort: 443, ToPort: 443, CidrIp: 0.0.0.0/0, Description: HTTPS to AWS APIs and updates via NAT }
        - { IpProtocol: tcp, FromPort: 80, ToPort: 80, CidrIp: 0.0.0.0/0, Description: HTTP package repositories via NAT }
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-web-sg" }

  DbSecurityGroup:
    Type: AWS::EC2::SecurityGroup
    Properties:
      GroupName: !Sub ${ProjectName}-db-sg
      GroupDescription: RDS MariaDB - port 3306 from web servers only
      VpcId:
        Fn::ImportValue: !Sub ${ProjectName}-VpcId
      SecurityGroupIngress:
        - IpProtocol: tcp
          FromPort: 3306
          ToPort: 3306
          SourceSecurityGroupId: !Ref WebSecurityGroup
          Description: MariaDB from web servers
      SecurityGroupEgress:
        - { IpProtocol: "-1", CidrIp: 127.0.0.1/32, Description: No outbound traffic }
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-db-sg" }

  EfsSecurityGroup:
    Type: AWS::EC2::SecurityGroup
    Properties:
      GroupName: !Sub ${ProjectName}-efs-sg
      GroupDescription: EFS mount targets - NFS from web servers only
      VpcId:
        Fn::ImportValue: !Sub ${ProjectName}-VpcId
      SecurityGroupIngress:
        - IpProtocol: tcp
          FromPort: 2049
          ToPort: 2049
          SourceSecurityGroupId: !Ref WebSecurityGroup
          Description: NFS from web servers
      SecurityGroupEgress:
        - { IpProtocol: "-1", CidrIp: 127.0.0.1/32, Description: No outbound traffic }
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-efs-sg" }

  # Egress rules as separate resources to avoid circular references between groups
  AlbEgressToWeb:
    Type: AWS::EC2::SecurityGroupEgress
    Properties:
      GroupId: !Ref AlbSecurityGroup
      IpProtocol: tcp
      FromPort: 80
      ToPort: 80
      DestinationSecurityGroupId: !Ref WebSecurityGroup
      Description: HTTP to web servers only

  WebEgressToDb:
    Type: AWS::EC2::SecurityGroupEgress
    Properties:
      GroupId: !Ref WebSecurityGroup
      IpProtocol: tcp
      FromPort: 3306
      ToPort: 3306
      DestinationSecurityGroupId: !Ref DbSecurityGroup
      Description: MariaDB

  WebEgressToEfs:
    Type: AWS::EC2::SecurityGroupEgress
    Properties:
      GroupId: !Ref WebSecurityGroup
      IpProtocol: tcp
      FromPort: 2049
      ToPort: 2049
      DestinationSecurityGroupId: !Ref EfsSecurityGroup
      Description: NFS to EFS

Outputs:
  AlbSecurityGroupId:
    Value: !Ref AlbSecurityGroup
    Export: { Name: !Sub "${ProjectName}-AlbSecurityGroupId" }
  WebSecurityGroupId:
    Value: !Ref WebSecurityGroup
    Export: { Name: !Sub "${ProjectName}-WebSecurityGroupId" }
  DbSecurityGroupId:
    Value: !Ref DbSecurityGroup
    Export: { Name: !Sub "${ProjectName}-DbSecurityGroupId" }
  EfsSecurityGroupId:
    Value: !Ref EfsSecurityGroup
    Export: { Name: !Sub "${ProjectName}-EfsSecurityGroupId" }
```

### *__V49_03-data.yaml__*

```yaml
AWSTemplateFormatVersion: "2010-09-09"
Description: >-
  Nordvik Fastigheter AB - tenant portal. Stack 03 (storage and database):
  RDS MariaDB in private data subnets (Multi-AZ), EFS for shared WordPress files,
  S3 bucket for backups (30 days) and generated secrets in Secrets Manager.

Parameters:
  ProjectName:
    Type: String
    Default: nordvik
  BucketSuffix:
    Type: String
    Default: 03timnor-01
    AllowedPattern: "^[a-z0-9-]{3,30}$"
  DbName:
    Type: String
    Default: wordpress
    AllowedPattern: "^[a-zA-Z][a-zA-Z0-9_]{1,30}$"
  DbInstanceClass:
    Type: String
    Default: db.t4g.micro
    Description: db.t4g.micro / db.t3.micro are free tier eligible (single-AZ).
  DbEngineVersion:
    Type: String
    Default: "11.4"
    Description: RDS for MariaDB major version (11.4 is an LTS release).
  DbAllocatedStorage:
    Type: Number
    Default: 20
    MinValue: 20
  DbMaxAllocatedStorage:
    Type: Number
    Default: 50
    Description: Storage autoscaling ceiling (database grows about 100 MB/month).
  DbMultiAZ:
    Type: String
    Default: "true"
    AllowedValues: ["true", "false"]
    Description: >-
      true = standby in the second AZ (requirement - survive the loss of an AZ).
      false = cheaper lab mode, inside the free tier.
  DbBackupRetentionDays:
    Type: Number
    Default: 1
    MinValue: 1
    MaxValue: 35
    Description: >-
      Automated RDS snapshots (point-in-time restore). 1 day is the maximum on AWS Free plan accounts;
      the 30-day requirement is met by the nightly dumps in the S3 backup bucket. Use 7 on a paid plan.
  DbDeletionProtection:
    Type: String
    Default: "false"
    AllowedValues: ["true", "false"]
  LogRetentionDays:
    Type: Number
    Default: 30

Conditions:
  IsMultiAZ: !Equals [!Ref DbMultiAZ, "true"]

Resources:
  # ---------------------------------------------------------------------------
  # Secrets - generated by AWS, never stored in the repository or on disk
  # ---------------------------------------------------------------------------
  DbMasterSecret:
    Type: AWS::SecretsManager::Secret
    Properties:
      Description: Nordvik portal - RDS master credentials
      GenerateSecretString:
        SecretStringTemplate: '{"username": "nordvikdbadmin"}'
        GenerateStringKey: password
        PasswordLength: 32
        ExcludePunctuation: true
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-db-master-secret" }
        - { Key: Project, Value: !Ref ProjectName }

  WpAdminSecret:
    Type: AWS::SecretsManager::Secret
    Properties:
      Description: Nordvik portal - initial WordPress administrator
      GenerateSecretString:
        SecretStringTemplate: '{"username": "nordvikadmin"}'
        GenerateStringKey: password
        PasswordLength: 24
        ExcludePunctuation: true
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-wp-admin-secret" }
        - { Key: Project, Value: !Ref ProjectName }

  # ---------------------------------------------------------------------------
  # Database - managed MariaDB, private, encrypted, TLS required
  # ---------------------------------------------------------------------------
  DbSubnetGroup:
    Type: AWS::RDS::DBSubnetGroup
    Properties:
      DBSubnetGroupName: !Sub ${ProjectName}-db-subnets
      DBSubnetGroupDescription: Private data subnets in two Availability Zones
      SubnetIds:
        - Fn::ImportValue: !Sub ${ProjectName}-DataSubnetA
        - Fn::ImportValue: !Sub ${ProjectName}-DataSubnetB

  DbParameterGroup:
    Type: AWS::RDS::DBParameterGroup
    Properties:
      DBParameterGroupName: !Sub ${ProjectName}-db-params
      Description: Nordvik MariaDB - TLS required, slow query log enabled
      Family: !Sub mariadb${DbEngineVersion}
      # MariaDB 11 parameter names (slow_query_log / long_query_time were renamed)
      Parameters:
        require_secure_transport: "1"
        log_slow_query: "1"
        log_slow_query_time: "2"
        log_output: FILE
        character_set_server: utf8mb4
        collation_server: utf8mb4_unicode_ci

  # Pre-created so the log retention is controlled (RDS would otherwise create them without expiry)
  DbErrorLogGroup:
    Type: AWS::Logs::LogGroup
    Properties:
      LogGroupName: !Sub /aws/rds/instance/${ProjectName}-db/error
      RetentionInDays: !Ref LogRetentionDays

  DbSlowQueryLogGroup:
    Type: AWS::Logs::LogGroup
    Properties:
      LogGroupName: !Sub /aws/rds/instance/${ProjectName}-db/slowquery
      RetentionInDays: !Ref LogRetentionDays

  Database:
    Type: AWS::RDS::DBInstance
    DeletionPolicy: Snapshot
    UpdateReplacePolicy: Snapshot
    DependsOn: [DbErrorLogGroup, DbSlowQueryLogGroup]
    Properties:
      DBInstanceIdentifier: !Sub ${ProjectName}-db
      Engine: mariadb
      EngineVersion: !Ref DbEngineVersion
      DBInstanceClass: !Ref DbInstanceClass
      DBName: !Ref DbName
      MasterUsername: !Sub "{{resolve:secretsmanager:${DbMasterSecret}:SecretString:username}}"
      MasterUserPassword: !Sub "{{resolve:secretsmanager:${DbMasterSecret}:SecretString:password}}"
      AllocatedStorage: !Ref DbAllocatedStorage
      MaxAllocatedStorage: !Ref DbMaxAllocatedStorage
      StorageType: gp3
      StorageEncrypted: true
      MultiAZ: !If [IsMultiAZ, true, false]
      PubliclyAccessible: false
      DBSubnetGroupName: !Ref DbSubnetGroup
      DBParameterGroupName: !Ref DbParameterGroup
      VPCSecurityGroups:
        - Fn::ImportValue: !Sub ${ProjectName}-DbSecurityGroupId
      BackupRetentionPeriod: !Ref DbBackupRetentionDays
      PreferredBackupWindow: "00:30-01:00"
      PreferredMaintenanceWindow: "sun:02:00-sun:03:00"
      AutoMinorVersionUpgrade: true
      CopyTagsToSnapshot: true
      DeletionProtection: !Ref DbDeletionProtection
      EnableCloudwatchLogsExports: [error, slowquery]
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-db" }
        - { Key: Project, Value: !Ref ProjectName }

  # ---------------------------------------------------------------------------
  # Shared file storage - wp-content (uploads, themes, plugins) survives server replacement
  # ---------------------------------------------------------------------------
  FileSystem:
    Type: AWS::EFS::FileSystem
    DeletionPolicy: Delete
    Properties:
      Encrypted: true
      PerformanceMode: generalPurpose
      ThroughputMode: bursting
      BackupPolicy:
        Status: DISABLED
      LifecyclePolicies:
        - TransitionToIA: AFTER_30_DAYS
        - TransitionToPrimaryStorageClass: AFTER_1_ACCESS
      FileSystemPolicy:
        Version: "2012-10-17"
        Statement:
          - Sid: DenyUnencryptedTransport
            Effect: Deny
            Principal: { AWS: "*" }
            Action: "*"
            Condition:
              Bool:
                aws:SecureTransport: "false"
          - Sid: AllowIamAuthorisedClientsViaMountTarget
            Effect: Allow
            Principal: { AWS: !Sub "arn:${AWS::Partition}:iam::${AWS::AccountId}:root" }
            Action:
              - elasticfilesystem:ClientMount
              - elasticfilesystem:ClientWrite
              # Without root access EFS squashes root to nobody and the bootstrap cannot create folders
              - elasticfilesystem:ClientRootAccess
            Condition:
              Bool:
                elasticfilesystem:AccessedViaMountTarget: "true"
      FileSystemTags:
        - { Key: Name, Value: !Sub "${ProjectName}-efs" }
        - { Key: Project, Value: !Ref ProjectName }

  MountTargetA:
    Type: AWS::EFS::MountTarget
    Properties:
      FileSystemId: !Ref FileSystem
      SubnetId:
        Fn::ImportValue: !Sub ${ProjectName}-DataSubnetA
      SecurityGroups:
        - Fn::ImportValue: !Sub ${ProjectName}-EfsSecurityGroupId

  MountTargetB:
    Type: AWS::EFS::MountTarget
    Properties:
      FileSystemId: !Ref FileSystem
      SubnetId:
        Fn::ImportValue: !Sub ${ProjectName}-DataSubnetB
      SecurityGroups:
        - Fn::ImportValue: !Sub ${ProjectName}-EfsSecurityGroupId

  # ---------------------------------------------------------------------------
  # Backup bucket - object storage outside the servers, 30 days of history
  #   db/<date>/...sql.gz         daily database dump, expires after 30 days
  #   files/wp-content/...        incremental file sync; old versions kept 30 days
  # The bucket policy that stops the servers from deleting is in stack 04 (IAM).
  # ---------------------------------------------------------------------------
  BackupBucket:
    Type: AWS::S3::Bucket
    DeletionPolicy: Retain
    UpdateReplacePolicy: Retain
    Properties:
      BucketName: !Sub ${ProjectName}-backup-${BucketSuffix}
      VersioningConfiguration:
        Status: Enabled
      PublicAccessBlockConfiguration:
        BlockPublicAcls: true
        BlockPublicPolicy: true
        IgnorePublicAcls: true
        RestrictPublicBuckets: true
      OwnershipControls:
        Rules:
          - ObjectOwnership: BucketOwnerEnforced
      BucketEncryption:
        ServerSideEncryptionConfiguration:
          - ServerSideEncryptionByDefault:
              SSEAlgorithm: AES256
            BucketKeyEnabled: true
      LifecycleConfiguration:
        Rules:
          - Id: expire-db-dumps-after-30-days
            Status: Enabled
            Prefix: db/
            ExpirationInDays: 30
            NoncurrentVersionExpiration:
              NoncurrentDays: 1
          - Id: keep-file-versions-30-days
            Status: Enabled
            Prefix: files/
            NoncurrentVersionExpiration:
              NoncurrentDays: 30
          - Id: housekeeping
            Status: Enabled
            AbortIncompleteMultipartUpload:
              DaysAfterInitiation: 7
            ExpiredObjectDeleteMarker: true
      Tags:
        - { Key: Name, Value: !Sub "${ProjectName}-backup-${BucketSuffix}" }
        - { Key: Project, Value: !Ref ProjectName }

Outputs:
  DbEndpoint:
    Value: !GetAtt Database.Endpoint.Address
    Export: { Name: !Sub "${ProjectName}-DbEndpoint" }
  DbInstanceId:
    Value: !Ref Database
    Export: { Name: !Sub "${ProjectName}-DbInstanceId" }
  DbName:
    Value: !Ref DbName
    Export: { Name: !Sub "${ProjectName}-DbName" }
  DbMasterSecretArn:
    Value: !Ref DbMasterSecret
    Export: { Name: !Sub "${ProjectName}-DbMasterSecretArn" }
  WpAdminSecretArn:
    Value: !Ref WpAdminSecret
    Export: { Name: !Sub "${ProjectName}-WpAdminSecretArn" }
  FileSystemId:
    Value: !Ref FileSystem
    Export: { Name: !Sub "${ProjectName}-FileSystemId" }
  FileSystemArn:
    Value: !GetAtt FileSystem.Arn
    Export: { Name: !Sub "${ProjectName}-FileSystemArn" }
  BackupBucketName:
    Value: !Ref BackupBucket
    Export: { Name: !Sub "${ProjectName}-BackupBucketName" }
  BackupBucketArn:
    Value: !GetAtt BackupBucket.Arn
    Export: { Name: !Sub "${ProjectName}-BackupBucketArn" }
```

### *__V49_04-iam.yaml__*

```yaml
AWSTemplateFormatVersion: "2010-09-09"
Description: >-
  Nordvik Fastigheter AB - tenant portal. Stack 04 (IAM, least privilege):
  IT operations admin role (3 people, MFA + office network), read-only consultant role,
  web server role (secrets, EFS, backup write without delete, logs/metrics) and the backup bucket policy.

Parameters:
  ProjectName:
    Type: String
    Default: nordvik
  AdminCidr:
    Type: String
    AllowedPattern: "^([0-9]{1,3}\\.){3}[0-9]{1,3}/([0-9]|[1-2][0-9]|3[0-2])$"
    Description: >-
      Network allowed to administer the environment. Lab - your own public IP/32.
      Production - Nordvik office network 198.51.100.0/24.
  RequireMfa:
    Type: String
    Default: "true"
    AllowedValues: ["true", "false"]
    Description: Require MFA to assume the IT operations and consultant roles.
  ConsultantAccountId:
    Type: String
    Default: ""
    AllowedPattern: "^$|^[0-9]{12}$"
    Description: Optional - the external consultant's own AWS account (cross-account access). Empty = IAM user in this account.
  ConsultantExternalId:
    Type: String
    Default: ""
    NoEcho: true
    Description: >-
      External ID the consultant must present when assuming the role cross-account.
      Agree on a random value with the consultant and pass it at deploy time - never commit it.

Rules:
  ExternalIdRequiredForCrossAccount:
    RuleCondition: !Not [!Equals [!Ref ConsultantAccountId, ""]]
    Assertions:
      - Assert: !Not [!Equals [!Ref ConsultantExternalId, ""]]
        AssertDescription: ConsultantExternalId must be set when ConsultantAccountId is used.

Conditions:
  MfaRequired: !Equals [!Ref RequireMfa, "true"]
  ConsultantIsExternal: !Not [!Equals [!Ref ConsultantAccountId, ""]]

Resources:
  # ===========================================================================
  # 1. Web server role - what the EC2 instances may do (no access keys on the servers)
  # ===========================================================================
  WebServerRole:
    Type: AWS::IAM::Role
    Properties:
      RoleName: !Sub ${ProjectName}-web-role
      Description: Nordvik web servers - read DB secrets, mount EFS, write (not delete) backups, ship logs and metrics
      AssumeRolePolicyDocument:
        Version: "2012-10-17"
        Statement:
          - Effect: Allow
            Principal: { Service: ec2.amazonaws.com }
            Action: sts:AssumeRole
      ManagedPolicyArns:
        # Session Manager instead of SSH - no open port 22, every session is logged in CloudTrail
        - !Sub arn:${AWS::Partition}:iam::aws:policy/AmazonSSMManagedInstanceCore
      Policies:
        - PolicyName: read-application-secrets
          PolicyDocument:
            Version: "2012-10-17"
            Statement:
              - Effect: Allow
                Action: secretsmanager:GetSecretValue
                Resource:
                  - Fn::ImportValue: !Sub ${ProjectName}-DbMasterSecretArn
                  - Fn::ImportValue: !Sub ${ProjectName}-WpAdminSecretArn
        - PolicyName: mount-shared-file-system
          PolicyDocument:
            Version: "2012-10-17"
            Statement:
              - Effect: Allow
                Action:
                  - elasticfilesystem:ClientMount
                  - elasticfilesystem:ClientWrite
                  - elasticfilesystem:ClientRootAccess   # bootstrap runs as root on the shared file system
                Resource:
                  Fn::ImportValue: !Sub ${ProjectName}-FileSystemArn
              - Effect: Allow
                Action: elasticfilesystem:DescribeMountTargets
                Resource: "*"
        - PolicyName: backup-read-write-no-delete
          PolicyDocument:
            Version: "2012-10-17"
            Statement:
              - Sid: ListBackupBucket
                Effect: Allow
                Action:
                  - s3:ListBucket
                  - s3:GetBucketLocation
                Resource:
                  Fn::ImportValue: !Sub ${ProjectName}-BackupBucketArn
              - Sid: ReadWriteBackupObjects
                Effect: Allow
                Action:
                  - s3:PutObject
                  - s3:GetObject
                  - s3:AbortMultipartUpload
                  - s3:ListMultipartUploadParts
                Resource: !Sub
                  - "${BucketArn}/*"
                  - BucketArn:
                      Fn::ImportValue: !Sub ${ProjectName}-BackupBucketArn
              - Sid: ExplicitlyDenyDelete
                Effect: Deny
                Action:
                  - s3:DeleteObject
                  - s3:DeleteObjectVersion
                  - s3:DeleteBucket
                  - s3:PutLifecycleConfiguration
                  - s3:PutBucketVersioning
                  - s3:PutBucketPolicy
                  - s3:DeleteBucketPolicy
                Resource:
                  - Fn::ImportValue: !Sub ${ProjectName}-BackupBucketArn
                  - !Sub
                    - "${BucketArn}/*"
                    - BucketArn:
                        Fn::ImportValue: !Sub ${ProjectName}-BackupBucketArn
        - PolicyName: ship-logs-and-metrics
          PolicyDocument:
            Version: "2012-10-17"
            Statement:
              - Sid: CustomMetricsInAgentNamespaceOnly
                Effect: Allow
                Action: cloudwatch:PutMetricData
                Resource: "*"
                Condition:
                  StringEquals:
                    cloudwatch:namespace: CWAgent
              - Sid: WriteOwnLogGroups
                Effect: Allow
                Action:
                  - logs:CreateLogStream
                  - logs:PutLogEvents
                  - logs:DescribeLogStreams
                Resource: !Sub arn:${AWS::Partition}:logs:${AWS::Region}:${AWS::AccountId}:log-group:/${ProjectName}/web/*
              - Sid: AgentDimensionLookup
                Effect: Allow
                Action:
                  - ec2:DescribeTags
                  - ec2:DescribeVolumes
                  - logs:DescribeLogGroups
                Resource: "*"
        - PolicyName: signal-cloudformation
          PolicyDocument:
            Version: "2012-10-17"
            Statement:
              - Effect: Allow
                Action: cloudformation:SignalResource
                Resource: !Sub arn:${AWS::Partition}:cloudformation:${AWS::Region}:${AWS::AccountId}:stack/${ProjectName}-app/*
      Tags:
        - { Key: Project, Value: !Ref ProjectName }

  WebServerInstanceProfile:
    Type: AWS::IAM::InstanceProfile
    Properties:
      InstanceProfileName: !Sub ${ProjectName}-web-profile
      Roles: [!Ref WebServerRole]

  # Resource policy as a second lock: even if the role policy were widened, the bucket refuses deletes
  BackupBucketPolicy:
    Type: AWS::S3::BucketPolicy
    Properties:
      Bucket:
        Fn::ImportValue: !Sub ${ProjectName}-BackupBucketName
      PolicyDocument:
        Version: "2012-10-17"
        Statement:
          - Sid: DenyDeleteForServersAndConsultant
            Effect: Deny
            Principal:
              AWS:
                - !GetAtt WebServerRole.Arn
                - !GetAtt ConsultantRole.Arn
            Action:
              - s3:DeleteObject
              - s3:DeleteObjectVersion
              - s3:PutLifecycleConfiguration
              - s3:PutBucketVersioning
            Resource:
              - Fn::ImportValue: !Sub ${ProjectName}-BackupBucketArn
              - !Sub
                - "${BucketArn}/*"
                - BucketArn:
                    Fn::ImportValue: !Sub ${ProjectName}-BackupBucketArn
          - Sid: DenyConsultantReadingBackupData
            Effect: Deny
            Principal:
              AWS: !GetAtt ConsultantRole.Arn
            Action: s3:GetObject*
            Resource: !Sub
              - "${BucketArn}/*"
              - BucketArn:
                  Fn::ImportValue: !Sub ${ProjectName}-BackupBucketArn
          - Sid: DenyInsecureTransport
            Effect: Deny
            Principal: "*"
            Action: s3:*
            Resource:
              - Fn::ImportValue: !Sub ${ProjectName}-BackupBucketArn
              - !Sub
                - "${BucketArn}/*"
                - BucketArn:
                    Fn::ImportValue: !Sub ${ProjectName}-BackupBucketArn
            Condition:
              Bool:
                aws:SecureTransport: "false"

  # ===========================================================================
  # 2. IT operations (3 people) - administer the whole environment
  #    Users sit in a group that may only assume the role; the role carries the rights.
  # ===========================================================================
  ItOpsRole:
    Type: AWS::IAM::Role
    Properties:
      RoleName: !Sub ${ProjectName}-it-ops-admin
      Description: Nordvik IT operations - full operation of the portal environment from the office network with MFA
      MaxSessionDuration: 14400
      AssumeRolePolicyDocument:
        Version: "2012-10-17"
        Statement:
          - Effect: Allow
            Principal: { AWS: !Sub "arn:${AWS::Partition}:iam::${AWS::AccountId}:root" }
            Action: [sts:AssumeRole, sts:TagSession]
            Condition: !If
              - MfaRequired
              - IpAddress:
                  aws:SourceIp: !Ref AdminCidr
                Bool:
                  aws:MultiFactorAuthPresent: "true"
              - IpAddress:
                  aws:SourceIp: !Ref AdminCidr
      ManagedPolicyArns:
        - !Sub arn:${AWS::Partition}:iam::aws:policy/PowerUserAccess
        - !Sub arn:${AWS::Partition}:iam::aws:policy/IAMReadOnlyAccess
      Policies:
        - PolicyName: manage-nordvik-iam-resources
          PolicyDocument:
            Version: "2012-10-17"
            Statement:
              - Sid: ManageProjectRolesAndProfiles
                Effect: Allow
                Action: iam:*
                Resource:
                  - !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:role/${ProjectName}-*
                  - !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:instance-profile/${ProjectName}-*
                  - !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:policy/${ProjectName}-*
                  - !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:user/${ProjectName}/*
                  - !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:group/${ProjectName}-consultants
              - Sid: ServiceLinkedRoles
                Effect: Allow
                Action: iam:CreateServiceLinkedRole
                Resource: "*"
        - PolicyName: guardrails
          PolicyDocument:
            Version: "2012-10-17"
            Statement:
              - Sid: NoPrivilegeEscalationOnOwnRoleOrGroup
                Effect: Deny
                Action:
                  - iam:AttachRolePolicy
                  - iam:DetachRolePolicy
                  - iam:PutRolePolicy
                  - iam:DeleteRolePolicy
                  - iam:UpdateAssumeRolePolicy
                  - iam:DeleteRole
                Resource: !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:role/${ProjectName}-it-ops-admin
              - Sid: DataMustStayInSweden
                Effect: Deny
                NotAction:
                  - iam:*
                  - sts:*
                  - organizations:*
                  - account:*
                  - budgets:*
                  - ce:*
                  - cur:*
                  - billing:*
                  - aws-portal:*
                  - pricing:*
                  - support:*
                  - health:*
                  - trustedadvisor:*
                  - cloudfront:*
                  - route53:*
                  - route53domains:*
                  - wafv2:*
                  - acm:*
                  - s3:ListAllMyBuckets
                  - s3:GetAccountPublicAccessBlock
                  - notifications:*
                # The account-wide budget stack (V49_08) is the only thing allowed in us-east-1
                NotResource:
                  - !Sub arn:${AWS::Partition}:cloudformation:us-east-1:${AWS::AccountId}:stack/${ProjectName}-budget/*
                  - !Sub arn:${AWS::Partition}:cloudformation:us-east-1:${AWS::AccountId}:changeSet/*
                Condition:
                  StringNotEquals:
                    aws:RequestedRegion: eu-north-1
              - Sid: ProtectAuditTrail
                Effect: Deny
                Action:
                  - cloudtrail:StopLogging
                  - cloudtrail:DeleteTrail
                  - cloudtrail:UpdateTrail
                  - cloudtrail:PutEventSelectors
                Resource: "*"
              - Sid: ShellAccessOnlyFromAdminNetwork
                Effect: Deny
                Action:
                  - ssm:StartSession
                  - ssm:SendCommand
                Resource: "*"
                Condition:
                  NotIpAddress:
                    aws:SourceIp: !Ref AdminCidr
                  Bool:
                    aws:ViaAWSService: "false"
      Tags:
        - { Key: Project, Value: !Ref ProjectName }

  ItOpsGroup:
    Type: AWS::IAM::Group
    Properties:
      GroupName: !Sub ${ProjectName}-it-ops
      Policies:
        - PolicyName: assume-it-ops-role
          PolicyDocument:
            Version: "2012-10-17"
            Statement:
              - Effect: Allow
                Action: sts:AssumeRole
                Resource: !GetAtt ItOpsRole.Arn
      ManagedPolicyArns:
        - !Ref SelfServiceCredentialsPolicy

  # Shared by both groups: users can set their own password and MFA device, nothing else
  SelfServiceCredentialsPolicy:
    Type: AWS::IAM::ManagedPolicy
    Properties:
      ManagedPolicyName: !Sub ${ProjectName}-self-service-credentials
      Description: Lets a Nordvik user manage only their own password and MFA device
      PolicyDocument:
        Version: "2012-10-17"
        Statement:
          - Sid: ManageOwnPasswordAndMfa
            Effect: Allow
            Action:
              - iam:ChangePassword
              - iam:GetUser
              - iam:ListMFADevices
              - iam:EnableMFADevice
              - iam:ResyncMFADevice
            Resource: !Sub "arn:${AWS::Partition}:iam::${AWS::AccountId}:user/${ProjectName}/${!aws:username}"
          - Sid: CreateOwnVirtualMfa
            Effect: Allow
            Action: iam:CreateVirtualMFADevice
            Resource: !Sub "arn:${AWS::Partition}:iam::${AWS::AccountId}:mfa/*"
          - Sid: ReadPasswordPolicy
            Effect: Allow
            Action:
              - iam:GetAccountPasswordPolicy
              - iam:ListVirtualMFADevices
            Resource: "*"

  # ===========================================================================
  # 3. External consultant - read only: instances, alarms, logs. No data, no secrets, no shell.
  # ===========================================================================
  ConsultantRole:
    Type: AWS::IAM::Role
    Properties:
      RoleName: !Sub ${ProjectName}-consultant-readonly
      Description: External consultant - view instances, alarms and logs only
      MaxSessionDuration: 3600
      AssumeRolePolicyDocument:
        Version: "2012-10-17"
        Statement:
          - Effect: Allow
            Principal:
              AWS: !If
                - ConsultantIsExternal
                - !Sub arn:${AWS::Partition}:iam::${ConsultantAccountId}:root
                - !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:root
            Action: sts:AssumeRole
            # Cross-account: the consultant's account must present the External ID.
            # Same account: the consultant user must be signed in with MFA.
            Condition: !If
              - ConsultantIsExternal
              - StringEquals:
                  sts:ExternalId: !Ref ConsultantExternalId
              - !If
                - MfaRequired
                - Bool:
                    aws:MultiFactorAuthPresent: "true"
                - !Ref AWS::NoValue
      ManagedPolicyArns:
        - !Sub arn:${AWS::Partition}:iam::aws:policy/job-function/ViewOnlyAccess
        - !Sub arn:${AWS::Partition}:iam::aws:policy/CloudWatchReadOnlyAccess
        - !Sub arn:${AWS::Partition}:iam::aws:policy/AmazonEC2ReadOnlyAccess
      Policies:
        - PolicyName: deny-data-and-secrets
          PolicyDocument:
            Version: "2012-10-17"
            Statement:
              - Sid: NoDataOrSecretAccess
                Effect: Deny
                Action:
                  - s3:GetObject*
                  - secretsmanager:GetSecretValue
                  - ssm:GetParameter*
                  - ssm:StartSession
                  - ssm:SendCommand
                  - ec2:GetPasswordData
                  - rds-db:connect
                  - kms:Decrypt
                Resource: "*"
      Tags:
        - { Key: Project, Value: !Ref ProjectName }

  ConsultantGroup:
    Type: AWS::IAM::Group
    Properties:
      GroupName: !Sub ${ProjectName}-consultants
      Policies:
        - PolicyName: assume-consultant-role
          PolicyDocument:
            Version: "2012-10-17"
            Statement:
              - Effect: Allow
                Action: sts:AssumeRole
                Resource: !GetAtt ConsultantRole.Arn
      ManagedPolicyArns:
        - !Ref SelfServiceCredentialsPolicy

Outputs:
  WebServerInstanceProfileArn:
    Value: !GetAtt WebServerInstanceProfile.Arn
    Export: { Name: !Sub "${ProjectName}-WebServerInstanceProfileArn" }
  WebServerRoleArn:
    Value: !GetAtt WebServerRole.Arn
    Export: { Name: !Sub "${ProjectName}-WebServerRoleArn" }
  ItOpsRoleArn:
    Value: !GetAtt ItOpsRole.Arn
  ItOpsSwitchRoleUrl:
    Value: !Sub https://signin.aws.amazon.com/switchrole?account=${AWS::AccountId}&roleName=${ItOpsRole}&displayName=Nordvik-ITOps
  ConsultantRoleArn:
    Value: !GetAtt ConsultantRole.Arn
  ConsultantSwitchRoleUrl:
    Value: !Sub https://signin.aws.amazon.com/switchrole?account=${AWS::AccountId}&roleName=${ConsultantRole}&displayName=Nordvik-Consultant
```

### *__V49_05-app.yaml__*

```yaml
AWSTemplateFormatVersion: "2010-09-09"
Description: >-
  Nordvik Fastigheter AB - tenant portal. Stack 05 (compute):
  Application Load Balancer, launch template with WordPress bootstrap, Auto Scaling group across
  two Availability Zones with CPU target tracking and month-end scheduled scaling, optional WAF,
  web log groups and automated weekly patching with Systems Manager.

Parameters:
  ProjectName:
    Type: String
    Default: nordvik
  AdminCidr:
    Type: String
    AllowedPattern: "^([0-9]{1,3}\\.){3}[0-9]{1,3}/([0-9]|[1-2][0-9]|3[0-2])$"
    Description: Only this network can reach /wp-admin and /wp-login.php (lab - own IP/32, production - 198.51.100.0/24).
  AlertEmail:
    Type: String
    Description: E-mail of the initial WordPress administrator.
  InstanceType:
    Type: String
    Default: t3.micro
    Description: t3.micro is free tier eligible in eu-north-1 and handles about 30 concurrent visitors below 70 percent CPU.
  AmiId:
    Type: AWS::SSM::Parameter::Value<AWS::EC2::Image::Id>
    Default: /aws/service/ami-amazon-linux-latest/al2023-ami-kernel-default-x86_64
    Description: Latest Amazon Linux 2023 - resolved on every deploy, so a redeploy rolls out a patched image.
  MinSize:
    Type: Number
    Default: 2
    MinValue: 2
    Description: At least one server per Availability Zone.
  MaxSize:
    Type: Number
    Default: 6
  MonthEndMinSize:
    Type: Number
    Default: 4
    Description: Pre-warmed capacity from the 25th to the 2nd (120 visitors / about 30 per server).
  CpuTargetPercent:
    Type: Number
    Default: 60
    Description: Target tracking keeps average CPU here, below the 70 percent alarm threshold.
  WordPressVersion:
    Type: String
    Default: latest
    Description: WordPress core version (pin, for example 6.8.3, for fully repeatable builds).
  WordPressLocale:
    Type: String
    Default: en_US
  CertificateArn:
    Type: String
    Default: ""
    Description: Optional ACM certificate ARN (eu-north-1). Empty = HTTP only (lab without a domain).
  DomainName:
    Type: String
    Default: ""
    Description: Optional public host name, for example portal.nordvik.se. Empty = use the ALB DNS name.
  EnableWaf:
    Type: String
    Default: "false"
    AllowedValues: ["true", "false"]
    Description: AWS WAF with managed rules (about 8-10 USD/month extra).
  LogRetentionDays:
    Type: Number
    Default: 30

Conditions:
  HasCertificate: !Not [!Equals [!Ref CertificateArn, ""]]
  HasDomain: !Not [!Equals [!Ref DomainName, ""]]
  CreateWaf: !Equals [!Ref EnableWaf, "true"]

Resources:
  # ===========================================================================
  # Log groups for the web tier (created before the servers start shipping logs)
  # ===========================================================================
  HttpdAccessLogGroup:
    Type: AWS::Logs::LogGroup
    Properties:
      LogGroupName: !Sub /${ProjectName}/web/httpd-access
      RetentionInDays: !Ref LogRetentionDays

  HttpdErrorLogGroup:
    Type: AWS::Logs::LogGroup
    Properties:
      LogGroupName: !Sub /${ProjectName}/web/httpd-error
      RetentionInDays: !Ref LogRetentionDays

  PhpErrorLogGroup:
    Type: AWS::Logs::LogGroup
    Properties:
      LogGroupName: !Sub /${ProjectName}/web/php-error
      RetentionInDays: !Ref LogRetentionDays

  BootstrapLogGroup:
    Type: AWS::Logs::LogGroup
    Properties:
      LogGroupName: !Sub /${ProjectName}/web/bootstrap
      RetentionInDays: !Ref LogRetentionDays

  BackupLogGroup:
    Type: AWS::Logs::LogGroup
    Properties:
      LogGroupName: !Sub /${ProjectName}/web/backup
      RetentionInDays: !Ref LogRetentionDays

  # ===========================================================================
  # Application Load Balancer
  # ===========================================================================
  LoadBalancer:
    Type: AWS::ElasticLoadBalancingV2::LoadBalancer
    Properties:
      Name: !Sub ${ProjectName}-alb
      Type: application
      Scheme: internet-facing
      IpAddressType: ipv4
      Subnets: !Split [",", !ImportValue { "Fn::Sub": "${ProjectName}-PublicSubnetIds" }]
      SecurityGroups:
        - Fn::ImportValue: !Sub ${ProjectName}-AlbSecurityGroupId
      LoadBalancerAttributes:
        - { Key: routing.http.drop_invalid_header_fields.enabled, Value: "true" }
        - { Key: routing.http.desync_mitigation_mode, Value: defensive }
        - { Key: idle_timeout.timeout_seconds, Value: "60" }
      Tags:
        - { Key: Project, Value: !Ref ProjectName }

  WebTargetGroup:
    Type: AWS::ElasticLoadBalancingV2::TargetGroup
    Properties:
      Name: !Sub ${ProjectName}-web-tg
      VpcId:
        Fn::ImportValue: !Sub ${ProjectName}-VpcId
      Protocol: HTTP
      Port: 80
      TargetType: instance
      HealthCheckProtocol: HTTP
      HealthCheckPath: /healthz.php
      HealthCheckIntervalSeconds: 15
      HealthCheckTimeoutSeconds: 5
      HealthyThresholdCount: 2
      UnhealthyThresholdCount: 3
      Matcher: { HttpCode: "200" }
      TargetGroupAttributes:
        - { Key: deregistration_delay.timeout_seconds, Value: "30" }
        - { Key: load_balancing.algorithm.type, Value: least_outstanding_requests }
      Tags:
        - { Key: Project, Value: !Ref ProjectName }

  HttpListener:
    Type: AWS::ElasticLoadBalancingV2::Listener
    Properties:
      LoadBalancerArn: !Ref LoadBalancer
      Protocol: HTTP
      Port: 80
      DefaultActions: !If
        - HasCertificate
        - - Type: redirect
            RedirectConfig: { Protocol: HTTPS, Port: "443", StatusCode: HTTP_301 }
        - - Type: forward
            TargetGroupArn: !Ref WebTargetGroup

  HttpsListener:
    Type: AWS::ElasticLoadBalancingV2::Listener
    Condition: HasCertificate
    Properties:
      LoadBalancerArn: !Ref LoadBalancer
      Protocol: HTTPS
      Port: 443
      SslPolicy: ELBSecurityPolicy-TLS13-1-2-2021-06
      Certificates:
        - CertificateArn: !Ref CertificateArn
      DefaultActions:
        - Type: forward
          TargetGroupArn: !Ref WebTargetGroup

  # --- Administrative access restricted at the edge (before traffic reaches any server) ---
  # admin-ajax.php is used by front-end features for all visitors and stays open
  AdminAjaxRule:
    Type: AWS::ElasticLoadBalancingV2::ListenerRule
    Properties:
      ListenerArn: !If [HasCertificate, !Ref HttpsListener, !Ref HttpListener]
      Priority: 10
      Conditions:
        - Field: path-pattern
          PathPatternConfig: { Values: [/wp-admin/admin-ajax.php] }
      Actions:
        - Type: forward
          TargetGroupArn: !Ref WebTargetGroup

  AdminFromAdminNetworkRule:
    Type: AWS::ElasticLoadBalancingV2::ListenerRule
    Properties:
      ListenerArn: !If [HasCertificate, !Ref HttpsListener, !Ref HttpListener]
      Priority: 20
      Conditions:
        - Field: path-pattern
          PathPatternConfig: { Values: [/wp-admin, /wp-admin/*, /wp-login.php, /xmlrpc.php] }
        - Field: source-ip
          SourceIpConfig: { Values: [!Ref AdminCidr] }
      Actions:
        - Type: forward
          TargetGroupArn: !Ref WebTargetGroup

  AdminBlockedRule:
    Type: AWS::ElasticLoadBalancingV2::ListenerRule
    Properties:
      ListenerArn: !If [HasCertificate, !Ref HttpsListener, !Ref HttpListener]
      Priority: 30
      Conditions:
        - Field: path-pattern
          PathPatternConfig: { Values: [/wp-admin, /wp-admin/*, /wp-login.php, /xmlrpc.php] }
      Actions:
        - Type: fixed-response
          FixedResponseConfig:
            StatusCode: "403"
            ContentType: text/plain
            MessageBody: Administrative access is only allowed from the Nordvik office network.

  # Internal files that must never be served
  SensitiveFilesRule:
    Type: AWS::ElasticLoadBalancingV2::ListenerRule
    Properties:
      ListenerArn: !If [HasCertificate, !Ref HttpsListener, !Ref HttpListener]
      Priority: 40
      Conditions:
        - Field: path-pattern
          PathPatternConfig: { Values: [/wp-config.php*, /.ht*, /readme.html, /license.txt, /wp-content/debug.log] }
      Actions:
        - Type: fixed-response
          FixedResponseConfig: { StatusCode: "404", ContentType: text/plain, MessageBody: Not found }

  # ===========================================================================
  # Optional AWS WAF - extra layer for OWASP top 10, known bad inputs and rate limiting
  # ===========================================================================
  WebAcl:
    Type: AWS::WAFv2::WebACL
    Condition: CreateWaf
    Properties:
      Name: !Sub ${ProjectName}-waf
      Scope: REGIONAL
      DefaultAction: { Allow: {} }
      VisibilityConfig:
        SampledRequestsEnabled: true
        CloudWatchMetricsEnabled: true
        MetricName: !Sub ${ProjectName}-waf
      Rules:
        - Name: aws-common
          Priority: 1
          OverrideAction: { None: {} }
          Statement:
            ManagedRuleGroupStatement:
              VendorName: AWS
              Name: AWSManagedRulesCommonRuleSet
              # Allow normal media uploads (default body limit is 8 KB)
              RuleActionOverrides:
                - Name: SizeRestrictions_BODY
                  ActionToUse: { Count: {} }
          VisibilityConfig: { SampledRequestsEnabled: true, CloudWatchMetricsEnabled: true, MetricName: aws-common }
        - Name: aws-known-bad-inputs
          Priority: 2
          OverrideAction: { None: {} }
          Statement:
            ManagedRuleGroupStatement: { VendorName: AWS, Name: AWSManagedRulesKnownBadInputsRuleSet }
          VisibilityConfig: { SampledRequestsEnabled: true, CloudWatchMetricsEnabled: true, MetricName: aws-known-bad-inputs }
        - Name: aws-wordpress
          Priority: 3
          OverrideAction: { None: {} }
          Statement:
            ManagedRuleGroupStatement: { VendorName: AWS, Name: AWSManagedRulesWordPressRuleSet }
          VisibilityConfig: { SampledRequestsEnabled: true, CloudWatchMetricsEnabled: true, MetricName: aws-wordpress }
        - Name: rate-limit-per-ip
          Priority: 4
          Action: { Block: {} }
          Statement:
            RateBasedStatement: { Limit: 1000, AggregateKeyType: IP }
          VisibilityConfig: { SampledRequestsEnabled: true, CloudWatchMetricsEnabled: true, MetricName: rate-limit-per-ip }

  WebAclAssociation:
    Type: AWS::WAFv2::WebACLAssociation
    Condition: CreateWaf
    Properties:
      ResourceArn: !Ref LoadBalancer
      WebACLArn: !GetAtt WebAcl.Arn

  # ===========================================================================
  # Launch template - every server is built identically from this definition
  # ===========================================================================
  WebLaunchTemplate:
    Type: AWS::EC2::LaunchTemplate
    Properties:
      LaunchTemplateName: !Sub ${ProjectName}-web-lt
      TagSpecifications:
        - ResourceType: launch-template
          Tags:
            - { Key: Project, Value: !Ref ProjectName }
      LaunchTemplateData:
        ImageId: !Ref AmiId
        InstanceType: !Ref InstanceType
        # 1-minute EC2 metrics so target tracking reacts within minutes to the month-end peak
        # (about 2 USD/month per server; basic 5-minute metrics would delay scale-out by 10-15 minutes)
        Monitoring:
          Enabled: true
        IamInstanceProfile:
          Arn:
            Fn::ImportValue: !Sub ${ProjectName}-WebServerInstanceProfileArn
        SecurityGroupIds:
          - Fn::ImportValue: !Sub ${ProjectName}-WebSecurityGroupId
        MetadataOptions:
          HttpTokens: required
          HttpPutResponseHopLimit: 1
          HttpEndpoint: enabled
          InstanceMetadataTags: enabled
        BlockDeviceMappings:
          - DeviceName: /dev/xvda
            Ebs:
              VolumeSize: 8
              VolumeType: gp3
              Encrypted: true
              DeleteOnTermination: true
        TagSpecifications:
          - ResourceType: instance
            Tags:
              - { Key: Name, Value: !Sub "${ProjectName}-web" }
              - { Key: Project, Value: !Ref ProjectName }
              - { Key: Role, Value: web }
              - { Key: PatchGroup, Value: !Sub "${ProjectName}-web" }
          - ResourceType: volume
            Tags:
              - { Key: Name, Value: !Sub "${ProjectName}-web-root" }
              - { Key: Project, Value: !Ref ProjectName }
        UserData:
          Fn::Base64: !Sub
            - |
              #!/bin/bash
              # Nordvik tenant portal - web server bootstrap (Amazon Linux 2023).
              # WordPress core on local disk, shared wp-content on EFS, secrets read at boot
              # through the instance role. No keys or passwords are stored in this script.
              set -euo pipefail
              exec > >(tee -a /var/log/nordvik-bootstrap.log) 2>&1

              REGION="${AWS::Region}"
              STACK="${AWS::StackName}"
              EFS_ID="${EfsId}"
              DB_HOST="${DbHost}"
              DB_NAME="${DbName}"
              DB_SECRET_ARN="${DbSecretArn}"
              WP_SECRET_ARN="${WpSecretArn}"
              SITE_URL="${SiteUrl}"
              ADMIN_EMAIL="${AlertEmail}"
              BACKUP_BUCKET="${BackupBucket}"
              WP_VERSION="${WordPressVersion}"
              WP_LOCALE="${WordPressLocale}"
              PROJECT="${ProjectName}"

              # On failure: copy this log to the backup bucket (files/bootstrap-failures/) before signalling,
              # so the cause can be read even after the instance has been terminated.
              signal() {
                if [ "$1" != "0" ]; then
                  { echo "----- service status -----"
                    systemctl --no-pager status php-fpm httpd 2>&1 | tail -30
                    echo "----- journal -----"
                    journalctl --no-pager -u php-fpm -u httpd -n 60 2>&1; } >> /var/log/nordvik-bootstrap.log
                  aws s3 cp /var/log/nordvik-bootstrap.log \
                    "s3://$BACKUP_BUCKET/files/bootstrap-failures/$(hostname)-$(date -u +%Y%m%dT%H%M%SZ).log" --region "$REGION" || true
                fi
                /opt/aws/bin/cfn-signal -e "$1" --stack "$STACK" --resource WebAutoScalingGroup --region "$REGION" || true
              }
              trap 'echo "BOOTSTRAP FAILED at line $LINENO: $BASH_COMMAND"; signal 1' ERR

              echo "== 1/8 Swap and packages"
              # 1 GiB swap as a safety margin on a 1 GiB server - short memory peaks slow down instead of crashing
              if [ ! -f /swapfile ]; then
                fallocate -l 1G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
                echo "/swapfile none swap defaults 0 0" >> /etc/fstab
                sysctl -w vm.swappiness=10 && echo "vm.swappiness = 10" > /etc/sysctl.d/90-swap.conf
              fi
              dnf install -y httpd php php-fpm php-mysqlnd php-gd php-mbstring php-xml php-intl php-opcache \
                amazon-efs-utils amazon-cloudwatch-agent aws-cfn-bootstrap mariadb105 jq

              echo "== 2/8 Mounting shared file system (TLS + IAM)"
              mkdir -p /mnt/efs
              grep -q "$EFS_ID" /etc/fstab || echo "$EFS_ID:/ /mnt/efs efs _netdev,tls,iam 0 0" >> /etc/fstab
              for i in $(seq 1 30); do mount -a -t efs && mountpoint -q /mnt/efs && break; echo "EFS not ready ($i)"; sleep 10; done
              mountpoint -q /mnt/efs
              mkdir -p /mnt/efs/wp-content/themes /mnt/efs/wp-content/plugins /mnt/efs/wp-content/uploads /mnt/efs/config /mnt/efs/state
              chown apache:apache /mnt/efs/wp-content /mnt/efs/wp-content/themes /mnt/efs/wp-content/plugins /mnt/efs/wp-content/uploads

              echo "== 3/8 Reading secrets through the instance role"
              DB_JSON=$(aws secretsmanager get-secret-value --region "$REGION" --secret-id "$DB_SECRET_ARN" --query SecretString --output text)
              DB_USER=$(jq -r .username <<<"$DB_JSON")
              DB_PASS=$(jq -r .password <<<"$DB_JSON")
              for i in $(seq 1 30); do MYSQL_PWD="$DB_PASS" mysql --ssl -h "$DB_HOST" -u "$DB_USER" -e "SELECT 1" "$DB_NAME" >/dev/null && break; echo "DB not ready ($i)"; sleep 10; done

              echo "== 4/8 Installing WordPress core"
              curl -fsSL -o /usr/local/bin/wp https://raw.githubusercontent.com/wp-cli/builds/gh-pages/phar/wp-cli.phar
              chmod 755 /usr/local/bin/wp
              WP="/usr/local/bin/wp --allow-root --path=/var/www/html"
              rm -rf /var/www/html && mkdir -p /var/www/html
              # Official tarball (no PHP zip extension needed); wp-content is replaced by the shared EFS copy
              if [ "$WP_VERSION" = "latest" ]; then WP_URL="https://wordpress.org/latest.tar.gz"; else WP_URL="https://wordpress.org/wordpress-$WP_VERSION.tar.gz"; fi
              curl -fsSL --retry 5 "$WP_URL" | tar -xz -C /var/www/html --strip-components=1
              rm -rf /var/www/html/wp-content
              ln -sfn /mnt/efs/wp-content /var/www/html/wp-content

              echo "== 5/8 Writing configuration"
              exec 9>/mnt/efs/state/bootstrap.lock
              flock 9
              if [ ! -s /mnt/efs/config/salts.php ]; then
                { echo "<?php"
                  for k in AUTH_KEY SECURE_AUTH_KEY LOGGED_IN_KEY NONCE_KEY AUTH_SALT SECURE_AUTH_SALT LOGGED_IN_SALT NONCE_SALT; do
                    echo "define('$k', '$(openssl rand -base64 48 | tr -d '\n')');"
                  done; } > /mnt/efs/config/salts.php
              fi
              chown root:apache /mnt/efs/config/salts.php && chmod 640 /mnt/efs/config/salts.php
              cat > /var/www/html/wp-config.php <<'PHP'
              <?php
              // Generated at boot by the Nordvik bootstrap - do not edit on the server.
              define('DB_NAME', '__DB_NAME__');
              define('DB_USER', '__DB_USER__');
              define('DB_PASSWORD', '__DB_PASS__');
              define('DB_HOST', '__DB_HOST__');
              define('DB_CHARSET', 'utf8mb4');
              define('DB_COLLATE', '');
              // TLS to RDS (the parameter group requires secure transport)
              define('MYSQL_CLIENT_FLAGS', MYSQLI_CLIENT_SSL | MYSQLI_CLIENT_SSL_DONT_VERIFY_SERVER_CERT);
              require_once '/mnt/efs/config/salts.php';
              $table_prefix = 'wp_';
              if (isset($_SERVER['HTTP_X_FORWARDED_PROTO']) && $_SERVER['HTTP_X_FORWARDED_PROTO'] === 'https') { $_SERVER['HTTPS'] = 'on'; }
              define('WP_HOME', '__SITE_URL__');
              define('WP_SITEURL', '__SITE_URL__');
              define('DISALLOW_FILE_EDIT', true);
              define('AUTOMATIC_UPDATER_DISABLED', true);
              define('FS_METHOD', 'direct');
              define('WP_DEBUG', false);
              if (!defined('ABSPATH')) { define('ABSPATH', __DIR__ . '/'); }
              require_once ABSPATH . 'wp-settings.php';
              PHP
              sed -i -e "s|__DB_NAME__|$DB_NAME|" -e "s|__DB_USER__|$DB_USER|" -e "s|__DB_PASS__|$DB_PASS|" \
                -e "s|__DB_HOST__|$DB_HOST|" -e "s|__SITE_URL__|$SITE_URL|g" /var/www/html/wp-config.php
              chown root:apache /var/www/html/wp-config.php && chmod 640 /var/www/html/wp-config.php

              if ! $WP core is-installed 2>/dev/null; then
                echo "First server - installing the WordPress site"
                WP_JSON=$(aws secretsmanager get-secret-value --region "$REGION" --secret-id "$WP_SECRET_ARN" --query SecretString --output text)
                $WP core install --url="$SITE_URL" --title="Nordvik Fastigheter Tenant Portal" \
                  --admin_user="$(jq -r .username <<<"$WP_JSON")" --admin_password="$(jq -r .password <<<"$WP_JSON")" \
                  --admin_email="$ADMIN_EMAIL" --skip-email
                $WP theme install twentytwentyfive --activate || $WP theme install twentytwentyfour --activate
                [ "$WP_LOCALE" = "en_US" ] || $WP language core install "$WP_LOCALE" --activate
                $WP rewrite structure '/%postname%/'
                chown -R apache:apache /mnt/efs/wp-content
              fi
              # Keep the portal out of search engines on every boot (noindex meta + robots.txt "Disallow: /")
              $WP option update blog_public 0
              # Static "under construction" start page - idempotent, so it is also added to existing sites
              if ! $WP post list --post_type=page --name=under-construction --field=ID | grep -q .; then
                PAGE_ID=$($WP post create --porcelain --post_type=page --post_status=publish \
                  --post_name=under-construction --post_title="Nordvik Fastigheter - Hyresgästportal" \
                  --post_content="<p><strong>Webbplatsen är under konstruktion.</strong> Hyresgästportalen öppnar snart. Kontakta Nordvik Fastigheter som vanligt under tiden.</p><p><em>This site is under construction. The tenant portal will open soon.</em></p>")
                $WP option update show_on_front page
                $WP option update page_on_front "$PAGE_ID"
                $WP post delete 1 --force || true
              fi
              flock -u 9

              echo "== 6/8 Configuring Apache and PHP"
              cat > /var/www/html/.htaccess <<'HTACCESS'
              # BEGIN WordPress
              <IfModule mod_rewrite.c>
              RewriteEngine On
              RewriteBase /
              RewriteRule ^index\.php$ - [L]
              RewriteCond %{REQUEST_FILENAME} !-f
              RewriteCond %{REQUEST_FILENAME} !-d
              RewriteRule . /index.php [L]
              </IfModule>
              # END WordPress
              HTACCESS
              cat > /var/www/html/healthz.php <<'PHP'
              <?php
              // Lightweight ALB health check - PHP is running on this server (no database call).
              header('Cache-Control: no-store');
              echo 'OK';
              PHP
              cat > /etc/httpd/conf.d/nordvik.conf <<'CONF'
              ServerTokens Prod
              ServerSignature Off
              TraceEnable Off
              <Directory "/var/www/html">
                  Options -Indexes +FollowSymLinks
                  AllowOverride All
                  Require all granted
              </Directory>
              # Never execute PHP from the upload folders
              <DirectoryMatch "^/(var/www/html|mnt/efs)/wp-content/uploads">
                  <FilesMatch "\.(php|phtml|phar)$">
                      Require all denied
                  </FilesMatch>
              </DirectoryMatch>
              <IfModule remoteip_module>
                  RemoteIPHeader X-Forwarded-For
                  RemoteIPInternalProxy ${VpcCidr}
              </IfModule>
              <IfModule headers_module>
                  Header always set X-Content-Type-Options "nosniff"
                  Header always set X-Frame-Options "SAMEORIGIN"
                  Header always set Referrer-Policy "strict-origin-when-cross-origin"
                  # Not indexed by search engines - also covers images and documents in uploads
                  Header always set X-Robots-Tag "noindex, nofollow"
              </IfModule>
              CONF
              cat > /etc/php.d/99-nordvik.ini <<'INI'
              expose_php = Off
              memory_limit = 256M
              upload_max_filesize = 64M
              post_max_size = 64M
              max_execution_time = 60
              INI
              # t3.micro has 1 GiB RAM. Each WordPress PHP worker uses 60-90 MB, so 6 workers plus Apache,
              # the CloudWatch agent and the OS fit without the kernel's OOM killer stopping services
              # under load. Workers are recycled after 500 requests to release leaked memory.
              # All values must be consistent (max_spare_servers may not exceed max_children).
              sed -i -e 's/^pm.max_children = .*/pm.max_children = 6/' \
                     -e 's/^pm.start_servers = .*/pm.start_servers = 2/' \
                     -e 's/^pm.min_spare_servers = .*/pm.min_spare_servers = 1/' \
                     -e 's/^pm.max_spare_servers = .*/pm.max_spare_servers = 3/' \
                     -e 's/^;*pm.max_requests = .*/pm.max_requests = 500/' /etc/php-fpm.d/www.conf
              grep -q '^pm.max_requests' /etc/php-fpm.d/www.conf || echo 'pm.max_requests = 500' >> /etc/php-fpm.d/www.conf
              # Self-healing: systemd restarts Apache or PHP-FPM if they ever die
              for svc in php-fpm httpd; do
                mkdir -p "/etc/systemd/system/$svc.service.d"
                printf '[Service]\nRestart=always\nRestartSec=5\n' > "/etc/systemd/system/$svc.service.d/restart.conf"
              done
              systemctl daemon-reload
              php-fpm -t
              httpd -t
              systemctl enable --now php-fpm httpd

              echo "== 7/8 Central monitoring (CloudWatch agent) and daily backup"
              cat > /opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json <<'CWA'
              {
                "agent": { "metrics_collection_interval": 60, "run_as_user": "root" },
                "metrics": {
                  "namespace": "CWAgent",
                  "append_dimensions": { "AutoScalingGroupName": "${!aws:AutoScalingGroupName}", "InstanceId": "${!aws:InstanceId}" },
                  "aggregation_dimensions": [["AutoScalingGroupName"]],
                  "metrics_collected": {
                    "mem": { "measurement": ["mem_used_percent", "mem_available_percent"] },
                    "disk": { "measurement": ["used_percent"], "resources": ["/"], "drop_device": true,
                              "ignore_file_system_types": ["nfs4", "tmpfs", "devtmpfs", "sysfs", "overlay"] }
                  }
                },
                "logs": { "logs_collected": { "files": { "collect_list": [
                  { "file_path": "/var/log/httpd/access_log", "log_group_name": "/__PROJECT__/web/httpd-access", "log_stream_name": "{instance_id}" },
                  { "file_path": "/var/log/httpd/error_log", "log_group_name": "/__PROJECT__/web/httpd-error", "log_stream_name": "{instance_id}" },
                  { "file_path": "/var/log/php-fpm/www-error.log", "log_group_name": "/__PROJECT__/web/php-error", "log_stream_name": "{instance_id}" },
                  { "file_path": "/var/log/nordvik-bootstrap.log", "log_group_name": "/__PROJECT__/web/bootstrap", "log_stream_name": "{instance_id}" },
                  { "file_path": "/var/log/nordvik-backup.log", "log_group_name": "/__PROJECT__/web/backup", "log_stream_name": "{instance_id}" }
                ] } } }
              }
              CWA
              sed -i "s|__PROJECT__|$PROJECT|g" /opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json
              /opt/aws/amazon-cloudwatch-agent/bin/amazon-cloudwatch-agent-ctl -a fetch-config -m ec2 -s \
                -c file:/opt/aws/amazon-cloudwatch-agent/etc/amazon-cloudwatch-agent.json

              mkdir -p /etc/nordvik
              printf 'REGION=%s\nDB_HOST=%s\nDB_NAME=%s\nDB_SECRET_ARN=%s\nBACKUP_BUCKET=%s\n' \
                "$REGION" "$DB_HOST" "$DB_NAME" "$DB_SECRET_ARN" "$BACKUP_BUCKET" > /etc/nordvik/backup.env
              chmod 600 /etc/nordvik/backup.env
              cat > /usr/local/bin/nordvik-backup.sh <<'BACKUP'
              #!/bin/bash
              # Daily backup of the WordPress database and shared files to S3 (kept 30 days by lifecycle rules).
              # Runs on every web server; an EFS lock and a date marker make sure only one server does the work.
              # The instance role can write but never delete - old versions are removed by S3 lifecycle only.
              set -euo pipefail
              exec >> /var/log/nordvik-backup.log 2>&1
              source /etc/nordvik/backup.env
              STATE=/mnt/efs/state
              exec 9>"$STATE/backup.lock"
              flock -n 9 || { echo "$(date -Is) backup already running on another server"; exit 0; }
              TODAY=$(date -u +%F)
              if [ "${!FORCE:-0}" != "1" ] && [ "$(cat "$STATE/last-backup" 2>/dev/null)" = "$TODAY" ]; then
                echo "$(date -Is) backup for $TODAY already done"; exit 0
              fi
              STAMP=$(date -u +%Y%m%dT%H%M%SZ)
              DB_JSON=$(aws secretsmanager get-secret-value --region "$REGION" --secret-id "$DB_SECRET_ARN" --query SecretString --output text)
              DB_USER=$(jq -r .username <<<"$DB_JSON")
              export MYSQL_PWD=$(jq -r .password <<<"$DB_JSON")
              echo "$(date -Is) dumping database $DB_NAME"
              mysqldump --ssl --single-transaction --quick --routines --triggers -h "$DB_HOST" -u "$DB_USER" "$DB_NAME" \
                | gzip -6 | aws s3 cp - "s3://$BACKUP_BUCKET/db/$TODAY/$DB_NAME-$STAMP.sql.gz" --region "$REGION"
              echo "$(date -Is) syncing wp-content"
              aws s3 sync /mnt/efs/wp-content "s3://$BACKUP_BUCKET/files/wp-content/" --region "$REGION" --only-show-errors
              printf '{"date":"%s","stamp":"%s","host":"%s"}\n' "$TODAY" "$STAMP" "$(hostname)" \
                | aws s3 cp - "s3://$BACKUP_BUCKET/files/last-backup.json" --region "$REGION"
              echo "$TODAY" > "$STATE/last-backup"
              echo "$(date -Is) backup $STAMP completed"
              BACKUP
              chmod 750 /usr/local/bin/nordvik-backup.sh
              cat > /etc/systemd/system/nordvik-backup.service <<'UNIT'
              [Unit]
              Description=Nordvik daily backup to S3
              After=network-online.target remote-fs.target
              [Service]
              Type=oneshot
              ExecStart=/usr/local/bin/nordvik-backup.sh
              UNIT
              cat > /etc/systemd/system/nordvik-backup.timer <<'UNIT'
              [Unit]
              Description=Run the Nordvik backup every night
              [Timer]
              OnCalendar=*-*-* 01:30:00 UTC
              RandomizedDelaySec=900
              [Install]
              WantedBy=timers.target
              UNIT
              systemctl daemon-reload
              systemctl enable --now nordvik-backup.timer

              echo "== 8/8 Self test"
              curl -fsS http://localhost/healthz.php
              echo "Bootstrap finished"
              signal 0
            - EfsId:
                Fn::ImportValue: !Sub ${ProjectName}-FileSystemId
              DbHost:
                Fn::ImportValue: !Sub ${ProjectName}-DbEndpoint
              DbName:
                Fn::ImportValue: !Sub ${ProjectName}-DbName
              DbSecretArn:
                Fn::ImportValue: !Sub ${ProjectName}-DbMasterSecretArn
              WpSecretArn:
                Fn::ImportValue: !Sub ${ProjectName}-WpAdminSecretArn
              BackupBucket:
                Fn::ImportValue: !Sub ${ProjectName}-BackupBucketName
              VpcCidr:
                Fn::ImportValue: !Sub ${ProjectName}-VpcCidr
              SiteUrl: !If
                - HasDomain
                - !If [HasCertificate, !Sub "https://${DomainName}", !Sub "http://${DomainName}"]
                - !If [HasCertificate, !Sub "https://${LoadBalancer.DNSName}", !Sub "http://${LoadBalancer.DNSName}"]

  # ===========================================================================
  # Auto Scaling group - two AZs, replaced via rolling update when the template changes
  # ===========================================================================
  WebAutoScalingGroup:
    Type: AWS::AutoScaling::AutoScalingGroup
    CreationPolicy:
      ResourceSignal:
        Count: !Ref MinSize
        Timeout: PT20M
    UpdatePolicy:
      AutoScalingRollingUpdate:
        MinInstancesInService: !Ref MinSize
        MaxBatchSize: 1
        PauseTime: PT20M
        WaitOnResourceSignals: true
        SuspendProcesses: [HealthCheck, ReplaceUnhealthy, AZRebalance, AlarmNotification, ScheduledActions]
      AutoScalingScheduledAction:
        IgnoreUnmodifiedGroupSizeProperties: true
    DependsOn: [HttpdAccessLogGroup, HttpdErrorLogGroup, PhpErrorLogGroup, BootstrapLogGroup, BackupLogGroup]
    Properties:
      AutoScalingGroupName: !Sub ${ProjectName}-web-asg
      VPCZoneIdentifier: !Split [",", !ImportValue { "Fn::Sub": "${ProjectName}-AppSubnetIds" }]
      LaunchTemplate:
        LaunchTemplateId: !Ref WebLaunchTemplate
        Version: !GetAtt WebLaunchTemplate.LatestVersionNumber
      MinSize: !Ref MinSize
      MaxSize: !Ref MaxSize
      DesiredCapacity: !Ref MinSize
      TargetGroupARNs: [!Ref WebTargetGroup]
      HealthCheckType: ELB
      HealthCheckGracePeriod: 600
      DefaultInstanceWarmup: 300
      CapacityRebalance: false
      MetricsCollection:
        - Granularity: 1Minute
          Metrics: [GroupInServiceInstances, GroupDesiredCapacity, GroupMinSize, GroupMaxSize]
      NotificationConfigurations:
        - TopicARN:
            Fn::ImportValue: !Sub ${ProjectName}-OpsAlertTopicArn
          NotificationTypes:
            - autoscaling:EC2_INSTANCE_LAUNCH_ERROR
            - autoscaling:EC2_INSTANCE_TERMINATE_ERROR
      Tags:
        - { Key: Project, Value: !Ref ProjectName, PropagateAtLaunch: false }

  CpuTargetTrackingPolicy:
    Type: AWS::AutoScaling::ScalingPolicy
    Properties:
      AutoScalingGroupName: !Ref WebAutoScalingGroup
      PolicyType: TargetTrackingScaling
      TargetTrackingConfiguration:
        PredefinedMetricSpecification:
          PredefinedMetricType: ASGAverageCPUUtilization
        TargetValue: !Ref CpuTargetPercent

  # Month-end (the 25th to the 2nd): pre-warm capacity before the tenants arrive
  MonthEndScaleUp:
    Type: AWS::AutoScaling::ScheduledAction
    Properties:
      AutoScalingGroupName: !Ref WebAutoScalingGroup
      Recurrence: "0 6 25 * *"
      TimeZone: Europe/Stockholm
      MinSize: !Ref MonthEndMinSize
      MaxSize: !Ref MaxSize

  MonthEndScaleDown:
    Type: AWS::AutoScaling::ScheduledAction
    Properties:
      AutoScalingGroupName: !Ref WebAutoScalingGroup
      Recurrence: "0 23 2 * *"
      TimeZone: Europe/Stockholm
      MinSize: !Ref MinSize
      MaxSize: !Ref MaxSize

  # ===========================================================================
  # Automated patching - less manual server maintenance for IT operations
  # ===========================================================================
  WeeklyPatchAssociation:
    Type: AWS::SSM::Association
    Properties:
      AssociationName: !Sub ${ProjectName}-web-weekly-patching
      Name: AWS-RunPatchBaseline
      ScheduleExpression: cron(0 3 ? * SUN *)
      Parameters:
        Operation: [Install]
        RebootOption: [NoReboot]
      Targets:
        - Key: tag:PatchGroup
          Values: [!Sub "${ProjectName}-web"]
      MaxConcurrency: "1"
      MaxErrors: "1"
      ComplianceSeverity: HIGH

Outputs:
  PortalUrl:
    Value: !If
      - HasDomain
      - !If [HasCertificate, !Sub "https://${DomainName}", !Sub "http://${DomainName}"]
      - !If [HasCertificate, !Sub "https://${LoadBalancer.DNSName}", !Sub "http://${LoadBalancer.DNSName}"]
    Export: { Name: !Sub "${ProjectName}-PortalUrl" }
  LoadBalancerDnsName:
    Value: !GetAtt LoadBalancer.DNSName
  LoadBalancerFullName:
    Value: !GetAtt LoadBalancer.LoadBalancerFullName
    Export: { Name: !Sub "${ProjectName}-AlbFullName" }
  TargetGroupFullName:
    Value: !GetAtt WebTargetGroup.TargetGroupFullName
    Export: { Name: !Sub "${ProjectName}-TargetGroupFullName" }
  AutoScalingGroupName:
    Value: !Ref WebAutoScalingGroup
    Export: { Name: !Sub "${ProjectName}-WebAsgName" }
```

### *__V49_06-monitoring.yaml__*

```yaml
AWSTemplateFormatVersion: "2010-09-09"
Description: >-
  Nordvik Fastigheter AB - tenant portal. Stack 06 (central monitoring):
  CloudWatch alarms for CPU, memory, disk and logs to the operations e-mail, a dashboard,
  and two serverless checks - an external portal health check and a backup freshness check.

Parameters:
  ProjectName:
    Type: String
    Default: nordvik
  CpuThreshold:
    Type: Number
    Default: 70
  MemoryThreshold:
    Type: Number
    Default: 80
    Description: >-
      Memory used, in percent. The alarm uses the kernel's MemAvailable (mem_available_percent below
      100 - this value), because mem_used_percent counts all page cache as free and stayed around 72 %
      on a server that was in fact 89 % full during testing.
  MemoryAvailableThreshold:
    Type: Number
    Default: 20
    Description: Must be 100 - MemoryThreshold (CloudFormation cannot subtract).
  DiskThreshold:
    Type: Number
    Default: 80
  DbFreeStorageThresholdBytes:
    Type: Number
    Default: 4294967296
    Description: 4 GiB free = 80 percent used of the initial 20 GiB.
  DbFreeMemoryThresholdBytes:
    Type: Number
    Default: 67108864
    Description: >-
      64 MiB freeable memory. MariaDB on RDS reserves about 3/4 of the instance memory for the
      InnoDB buffer pool, so a healthy db.t4g.micro (1 GiB) idles at about 170 MB freeable.
      The first version used 200 MiB (20 percent), which is above that baseline and kept the
      alarm in ALARM from the moment the database was created. 64 MiB only fires when the
      database is genuinely short of memory.
  HealthCheckRate:
    Type: String
    Default: rate(5 minutes)
  LogRetentionDays:
    Type: Number
    Default: 30

Resources:
  # ===========================================================================
  # Web tier alarms (requirement: CPU > 70 % for 5 min, memory > 80 %, disk > 80 %)
  # Statistic Maximum on the Auto Scaling group dimension = alarm if ANY server crosses the line
  # ===========================================================================
  WebCpuHighAlarm:
    Type: AWS::CloudWatch::Alarm
    Properties:
      AlarmName: !Sub ${ProjectName}-web-cpu-high
      AlarmDescription: !Sub A web server has used more than ${CpuThreshold} percent CPU for 5 minutes
      Namespace: AWS/EC2
      MetricName: CPUUtilization
      Dimensions:
        - Name: AutoScalingGroupName
          Value:
            Fn::ImportValue: !Sub ${ProjectName}-WebAsgName
      Statistic: Maximum
      Period: 300
      EvaluationPeriods: 1
      Threshold: !Ref CpuThreshold
      ComparisonOperator: GreaterThanThreshold
      TreatMissingData: notBreaching
      AlarmActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]
      OKActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]

  # Memory and disk come from the CloudWatch agent with per-instance dimensions. A Metrics Insights
  # query takes the highest value across all servers in the group, so the alarm works no matter
  # which instances exist right now (the ASG-only rollup metric proved unreliable in testing).
  WebMemoryHighAlarm:
    Type: AWS::CloudWatch::Alarm
    Properties:
      AlarmName: !Sub ${ProjectName}-web-memory-high
      AlarmDescription: !Sub >-
        A web server uses more than ${MemoryThreshold} percent memory
        (less than ${MemoryAvailableThreshold} percent available according to the kernel)
      Metrics:
        - Id: memory
          Expression: !Sub
            - "SELECT MIN(mem_available_percent) FROM CWAgent WHERE AutoScalingGroupName = '${Asg}'"
            - Asg:
                Fn::ImportValue: !Sub ${ProjectName}-WebAsgName
          Period: 300
          ReturnData: true
      EvaluationPeriods: 1
      Threshold: !Ref MemoryAvailableThreshold
      ComparisonOperator: LessThanThreshold
      TreatMissingData: notBreaching
      AlarmActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]
      OKActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]

  WebDiskHighAlarm:
    Type: AWS::CloudWatch::Alarm
    Properties:
      AlarmName: !Sub ${ProjectName}-web-disk-high
      AlarmDescription: !Sub The root disk of a web server is more than ${DiskThreshold} percent full
      Metrics:
        - Id: disk
          Expression: !Sub
            - "SELECT MAX(disk_used_percent) FROM CWAgent WHERE AutoScalingGroupName = '${Asg}' AND path = '/'"
            - Asg:
                Fn::ImportValue: !Sub ${ProjectName}-WebAsgName
          Period: 300
          ReturnData: true
      EvaluationPeriods: 1
      Threshold: !Ref DiskThreshold
      ComparisonOperator: GreaterThanThreshold
      TreatMissingData: notBreaching
      AlarmActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]
      OKActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]

  # ===========================================================================
  # Database alarms
  # ===========================================================================
  DbCpuHighAlarm:
    Type: AWS::CloudWatch::Alarm
    Properties:
      AlarmName: !Sub ${ProjectName}-db-cpu-high
      AlarmDescription: !Sub The database has used more than ${CpuThreshold} percent CPU for 5 minutes
      Namespace: AWS/RDS
      MetricName: CPUUtilization
      Dimensions:
        - Name: DBInstanceIdentifier
          Value:
            Fn::ImportValue: !Sub ${ProjectName}-DbInstanceId
      Statistic: Average
      Period: 300
      EvaluationPeriods: 1
      Threshold: !Ref CpuThreshold
      ComparisonOperator: GreaterThanThreshold
      AlarmActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]
      OKActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]

  DbStorageLowAlarm:
    Type: AWS::CloudWatch::Alarm
    Properties:
      AlarmName: !Sub ${ProjectName}-db-disk-high
      AlarmDescription: Database storage is more than 80 percent used
      Namespace: AWS/RDS
      MetricName: FreeStorageSpace
      Dimensions:
        - Name: DBInstanceIdentifier
          Value:
            Fn::ImportValue: !Sub ${ProjectName}-DbInstanceId
      Statistic: Minimum
      Period: 300
      EvaluationPeriods: 1
      Threshold: !Ref DbFreeStorageThresholdBytes
      ComparisonOperator: LessThanThreshold
      AlarmActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]
      OKActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]

  DbMemoryLowAlarm:
    Type: AWS::CloudWatch::Alarm
    Properties:
      AlarmName: !Sub ${ProjectName}-db-memory-high
      AlarmDescription: Database freeable memory below 64 MiB - the database is short of memory
      Namespace: AWS/RDS
      MetricName: FreeableMemory
      Dimensions:
        - Name: DBInstanceIdentifier
          Value:
            Fn::ImportValue: !Sub ${ProjectName}-DbInstanceId
      Statistic: Minimum
      Period: 300
      EvaluationPeriods: 2
      Threshold: !Ref DbFreeMemoryThresholdBytes
      ComparisonOperator: LessThanThreshold
      AlarmActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]
      OKActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]

  # ===========================================================================
  # Load balancer alarms
  # ===========================================================================
  AlbUnhealthyHostsAlarm:
    Type: AWS::CloudWatch::Alarm
    Properties:
      AlarmName: !Sub ${ProjectName}-alb-unhealthy-hosts
      AlarmDescription: At least one web server fails the load balancer health check
      Namespace: AWS/ApplicationELB
      MetricName: UnHealthyHostCount
      Dimensions:
        - Name: LoadBalancer
          Value:
            Fn::ImportValue: !Sub ${ProjectName}-AlbFullName
        - Name: TargetGroup
          Value:
            Fn::ImportValue: !Sub ${ProjectName}-TargetGroupFullName
      Statistic: Maximum
      Period: 60
      EvaluationPeriods: 5
      Threshold: 0
      ComparisonOperator: GreaterThanThreshold
      TreatMissingData: notBreaching
      AlarmActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]
      OKActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]

  AlbTarget5xxAlarm:
    Type: AWS::CloudWatch::Alarm
    Properties:
      AlarmName: !Sub ${ProjectName}-alb-5xx-errors
      AlarmDescription: More than 20 server errors (HTTP 5xx) from the web servers in 5 minutes
      Namespace: AWS/ApplicationELB
      MetricName: HTTPCode_Target_5XX_Count
      Dimensions:
        - Name: LoadBalancer
          Value:
            Fn::ImportValue: !Sub ${ProjectName}-AlbFullName
      Statistic: Sum
      Period: 300
      EvaluationPeriods: 1
      Threshold: 20
      ComparisonOperator: GreaterThanThreshold
      TreatMissingData: notBreaching
      AlarmActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]

  # ===========================================================================
  # Log based alarm - PHP fatal errors in the central log group
  # ===========================================================================
  PhpFatalMetricFilter:
    Type: AWS::Logs::MetricFilter
    Properties:
      LogGroupName: !Sub /${ProjectName}/web/php-error
      FilterPattern: '"PHP Fatal error"'
      MetricTransformations:
        - MetricNamespace: Nordvik/Portal
          MetricName: PhpFatalErrors
          MetricValue: "1"
          DefaultValue: 0

  PhpFatalAlarm:
    Type: AWS::CloudWatch::Alarm
    Properties:
      AlarmName: !Sub ${ProjectName}-php-fatal-errors
      AlarmDescription: PHP fatal errors were logged on the web servers
      Namespace: Nordvik/Portal
      MetricName: PhpFatalErrors
      Statistic: Sum
      Period: 300
      EvaluationPeriods: 1
      Threshold: 0
      ComparisonOperator: GreaterThanThreshold
      TreatMissingData: notBreaching
      AlarmActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]

  # ===========================================================================
  # Serverless check 1 - external health check of the portal (runs outside the VPC)
  # ===========================================================================
  HealthCheckLogGroup:
    Type: AWS::Logs::LogGroup
    Properties:
      LogGroupName: !Sub /aws/lambda/${ProjectName}-portal-healthcheck
      RetentionInDays: !Ref LogRetentionDays

  HealthCheckRole:
    Type: AWS::IAM::Role
    Properties:
      RoleName: !Sub ${ProjectName}-healthcheck-lambda-role
      Description: Portal health check - publish custom metrics and write its own logs only
      AssumeRolePolicyDocument:
        Version: "2012-10-17"
        Statement:
          - Effect: Allow
            Principal: { Service: lambda.amazonaws.com }
            Action: sts:AssumeRole
      Policies:
        - PolicyName: metrics-and-logs
          PolicyDocument:
            Version: "2012-10-17"
            Statement:
              - Effect: Allow
                Action: cloudwatch:PutMetricData
                Resource: "*"
                Condition:
                  StringEquals:
                    cloudwatch:namespace: Nordvik/Portal
              - Effect: Allow
                Action: [logs:CreateLogStream, logs:PutLogEvents]
                Resource: !Sub ${HealthCheckLogGroup.Arn}

  HealthCheckFunction:
    Type: AWS::Lambda::Function
    DependsOn: HealthCheckLogGroup
    Properties:
      FunctionName: !Sub ${ProjectName}-portal-healthcheck
      Description: Checks the portal from the internet and verifies that wp-admin is blocked for non-office networks
      Runtime: python3.12
      Architectures: [arm64]
      Handler: index.handler
      MemorySize: 128
      Timeout: 30
      Role: !GetAtt HealthCheckRole.Arn
      Environment:
        Variables:
          PORTAL_URL:
            Fn::ImportValue: !Sub ${ProjectName}-PortalUrl
          METRIC_NAMESPACE: Nordvik/Portal
      Code:
        ZipFile: |
          """External synthetic health check for the Nordvik tenant portal.

          Publishes to CloudWatch (namespace Nordvik/Portal):
            PortalAvailable  - 1 if the start page answers HTTP 200, otherwise 0
            ResponseTimeMs   - response time for the start page
            AdminLockdownOk  - 1 if /wp-admin/ is blocked (HTTP 403) from a non-office network
          """
          import os
          import time
          import urllib.error
          import urllib.request

          import boto3

          cloudwatch = boto3.client("cloudwatch")
          URL = os.environ["PORTAL_URL"].rstrip("/")
          NAMESPACE = os.environ.get("METRIC_NAMESPACE", "Nordvik/Portal")


          def fetch(url):
              request = urllib.request.Request(url, headers={"User-Agent": "nordvik-healthcheck/1.0"})
              start = time.monotonic()
              try:
                  with urllib.request.urlopen(request, timeout=10) as response:
                      response.read()
                      status = response.status
              except urllib.error.HTTPError as error:
                  status = error.code
              except Exception as error:  # timeout, DNS, connection refused
                  print(f"Request to {url} failed: {error}")
                  status = 0
              return status, round((time.monotonic() - start) * 1000)


          def handler(event, context):
              home_status, home_ms = fetch(URL + "/")
              admin_status, _ = fetch(URL + "/wp-admin/")
              available = 1 if home_status == 200 else 0
              lockdown_ok = 1 if admin_status == 403 else 0
              cloudwatch.put_metric_data(
                  Namespace=NAMESPACE,
                  MetricData=[
                      {"MetricName": "PortalAvailable", "Value": available, "Unit": "Count"},
                      {"MetricName": "ResponseTimeMs", "Value": home_ms, "Unit": "Milliseconds"},
                      {"MetricName": "AdminLockdownOk", "Value": lockdown_ok, "Unit": "Count"},
                  ],
              )
              result = {"home": home_status, "ms": home_ms, "wp_admin": admin_status}
              print(result)
              return result
      Tags:
        - { Key: Project, Value: !Ref ProjectName }

  HealthCheckSchedule:
    Type: AWS::Events::Rule
    Properties:
      Name: !Sub ${ProjectName}-portal-healthcheck-schedule
      ScheduleExpression: !Ref HealthCheckRate
      State: ENABLED
      Targets:
        - Id: healthcheck
          Arn: !GetAtt HealthCheckFunction.Arn

  HealthCheckInvokePermission:
    Type: AWS::Lambda::Permission
    Properties:
      FunctionName: !Ref HealthCheckFunction
      Action: lambda:InvokeFunction
      Principal: events.amazonaws.com
      SourceArn: !GetAtt HealthCheckSchedule.Arn

  PortalDownAlarm:
    Type: AWS::CloudWatch::Alarm
    Properties:
      AlarmName: !Sub ${ProjectName}-portal-unavailable
      AlarmDescription: The portal start page did not answer HTTP 200 from the internet in two checks in a row
      Namespace: Nordvik/Portal
      MetricName: PortalAvailable
      Statistic: Minimum
      Period: 300
      EvaluationPeriods: 2
      Threshold: 1
      ComparisonOperator: LessThanThreshold
      TreatMissingData: breaching
      AlarmActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]
      OKActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]

  AdminExposedAlarm:
    Type: AWS::CloudWatch::Alarm
    Properties:
      AlarmName: !Sub ${ProjectName}-admin-exposed
      AlarmDescription: wp-admin was reachable from a network outside the admin CIDR - check the ALB listener rules
      Namespace: Nordvik/Portal
      MetricName: AdminLockdownOk
      Statistic: Minimum
      Period: 300
      EvaluationPeriods: 1
      Threshold: 1
      ComparisonOperator: LessThanThreshold
      TreatMissingData: notBreaching
      AlarmActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]

  # ===========================================================================
  # Serverless check 2 - backup freshness (did last night's backup reach S3?)
  # ===========================================================================
  BackupCheckLogGroup:
    Type: AWS::Logs::LogGroup
    Properties:
      LogGroupName: !Sub /aws/lambda/${ProjectName}-backup-check
      RetentionInDays: !Ref LogRetentionDays

  BackupCheckRole:
    Type: AWS::IAM::Role
    Properties:
      RoleName: !Sub ${ProjectName}-backupcheck-lambda-role
      Description: Backup check - list the backup bucket (no read of contents), publish metrics, write own logs
      AssumeRolePolicyDocument:
        Version: "2012-10-17"
        Statement:
          - Effect: Allow
            Principal: { Service: lambda.amazonaws.com }
            Action: sts:AssumeRole
      Policies:
        - PolicyName: list-backups-metrics-logs
          PolicyDocument:
            Version: "2012-10-17"
            Statement:
              - Effect: Allow
                Action: s3:ListBucket
                Resource:
                  Fn::ImportValue: !Sub ${ProjectName}-BackupBucketArn
              - Effect: Allow
                Action: cloudwatch:PutMetricData
                Resource: "*"
                Condition:
                  StringEquals:
                    cloudwatch:namespace: Nordvik/Portal
              - Effect: Allow
                Action: [logs:CreateLogStream, logs:PutLogEvents]
                Resource: !Sub ${BackupCheckLogGroup.Arn}

  BackupCheckFunction:
    Type: AWS::Lambda::Function
    DependsOn: BackupCheckLogGroup
    Properties:
      FunctionName: !Sub ${ProjectName}-backup-check
      Description: Publishes the age in hours of the newest database dump and file sync in the backup bucket
      Runtime: python3.12
      Architectures: [arm64]
      Handler: index.handler
      MemorySize: 128
      Timeout: 60
      Role: !GetAtt BackupCheckRole.Arn
      Environment:
        Variables:
          BACKUP_BUCKET:
            Fn::ImportValue: !Sub ${ProjectName}-BackupBucketName
          METRIC_NAMESPACE: Nordvik/Portal
      Code:
        ZipFile: |
          """Backup freshness check for the Nordvik tenant portal.

          Lists (never reads) the backup bucket and publishes:
            DbBackupAgeHours    - age of the newest object under db/
            FileBackupAgeHours  - age of files/last-backup.json (written after each file sync)
          9999 means that no backup was found.
          """
          import datetime
          import os

          import boto3

          s3 = boto3.client("s3")
          cloudwatch = boto3.client("cloudwatch")
          BUCKET = os.environ["BACKUP_BUCKET"]
          NAMESPACE = os.environ.get("METRIC_NAMESPACE", "Nordvik/Portal")


          def newest(prefix):
              latest = None
              for page in s3.get_paginator("list_objects_v2").paginate(Bucket=BUCKET, Prefix=prefix):
                  for item in page.get("Contents", []):
                      if latest is None or item["LastModified"] > latest:
                          latest = item["LastModified"]
              return latest


          def age_hours(timestamp):
              if timestamp is None:
                  return 9999.0
              now = datetime.datetime.now(datetime.timezone.utc)
              return round((now - timestamp).total_seconds() / 3600, 2)


          def handler(event, context):
              db_age = age_hours(newest("db/"))
              files_age = age_hours(newest("files/last-backup.json"))
              cloudwatch.put_metric_data(
                  Namespace=NAMESPACE,
                  MetricData=[
                      {"MetricName": "DbBackupAgeHours", "Value": db_age, "Unit": "None"},
                      {"MetricName": "FileBackupAgeHours", "Value": files_age, "Unit": "None"},
                  ],
              )
              result = {"db_backup_age_hours": db_age, "file_backup_age_hours": files_age}
              print(result)
              return result
      Tags:
        - { Key: Project, Value: !Ref ProjectName }

  BackupCheckSchedule:
    Type: AWS::Events::Rule
    Properties:
      Name: !Sub ${ProjectName}-backup-check-schedule
      ScheduleExpression: rate(1 hour)
      State: ENABLED
      Targets:
        - Id: backupcheck
          Arn: !GetAtt BackupCheckFunction.Arn

  BackupCheckInvokePermission:
    Type: AWS::Lambda::Permission
    Properties:
      FunctionName: !Ref BackupCheckFunction
      Action: lambda:InvokeFunction
      Principal: events.amazonaws.com
      SourceArn: !GetAtt BackupCheckSchedule.Arn

  BackupStaleAlarm:
    Type: AWS::CloudWatch::Alarm
    Properties:
      AlarmName: !Sub ${ProjectName}-backup-stale
      AlarmDescription: No database backup has reached S3 in the last 26 hours
      Namespace: Nordvik/Portal
      MetricName: DbBackupAgeHours
      Statistic: Maximum
      Period: 3600
      EvaluationPeriods: 1
      Threshold: 26
      ComparisonOperator: GreaterThanThreshold
      TreatMissingData: breaching
      AlarmActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]
      OKActions: [!ImportValue { "Fn::Sub": "${ProjectName}-OpsAlertTopicArn" }]

  # ===========================================================================
  # Dashboard - one place for IT operations and the consultant
  # A graph widget can only hold one Metrics Insights (SELECT) query, so memory
  # and disk have one widget each.
  # ===========================================================================
  Dashboard:
    Type: AWS::CloudWatch::Dashboard
    Properties:
      DashboardName: !Sub ${ProjectName}-operations
      DashboardBody: !Sub
        - |
          {
            "widgets": [
              { "type": "text", "x": 0, "y": 0, "width": 24, "height": 1,
                "properties": { "markdown": "## Nordvik tenant portal - operations overview (${AWS::Region})" } },
              { "type": "metric", "x": 0, "y": 1, "width": 8, "height": 6,
                "properties": { "title": "Web CPU % (max per group)", "region": "${AWS::Region}", "stat": "Maximum", "period": 300,
                  "metrics": [["AWS/EC2", "CPUUtilization", "AutoScalingGroupName", "${Asg}"]],
                  "annotations": { "horizontal": [{ "value": ${CpuThreshold}, "label": "Alarm" }] } } },
              { "type": "metric", "x": 8, "y": 1, "width": 4, "height": 6,
                "properties": { "title": "Web memory available % (lowest)", "region": "${AWS::Region}", "stat": "Minimum", "period": 300,
                  "metrics": [[{ "expression": "SELECT MIN(mem_available_percent) FROM CWAgent WHERE AutoScalingGroupName = '${Asg}'", "label": "Memory available %", "id": "mem" }]],
                  "yAxis": { "left": { "min": 0, "max": 100 } },
                  "annotations": { "horizontal": [{ "value": ${MemoryAvailableThreshold}, "label": "Alarm (below)" }] } } },
              { "type": "metric", "x": 12, "y": 1, "width": 4, "height": 6,
                "properties": { "title": "Web disk used % (highest)", "region": "${AWS::Region}", "stat": "Maximum", "period": 300,
                  "metrics": [[{ "expression": "SELECT MAX(disk_used_percent) FROM CWAgent WHERE AutoScalingGroupName = '${Asg}' AND path = '/'", "label": "Disk used %", "id": "disk" }]],
                  "yAxis": { "left": { "min": 0, "max": 100 } },
                  "annotations": { "horizontal": [{ "value": ${DiskThreshold}, "label": "Alarm (above)" }] } } },
              { "type": "metric", "x": 16, "y": 1, "width": 8, "height": 6,
                "properties": { "title": "Servers in service", "region": "${AWS::Region}", "stat": "Average", "period": 60,
                  "metrics": [["AWS/AutoScaling", "GroupInServiceInstances", "AutoScalingGroupName", "${Asg}"],
                              ["AWS/ApplicationELB", "HealthyHostCount", "TargetGroup", "${Tg}", "LoadBalancer", "${Alb}"]] } },
              { "type": "metric", "x": 0, "y": 7, "width": 8, "height": 6,
                "properties": { "title": "Requests and 5xx", "region": "${AWS::Region}", "stat": "Sum", "period": 300,
                  "metrics": [["AWS/ApplicationELB", "RequestCount", "LoadBalancer", "${Alb}"],
                              ["AWS/ApplicationELB", "HTTPCode_Target_5XX_Count", "LoadBalancer", "${Alb}"]] } },
              { "type": "metric", "x": 8, "y": 7, "width": 8, "height": 6,
                "properties": { "title": "Database CPU %", "region": "${AWS::Region}", "stat": "Average", "period": 300,
                  "metrics": [["AWS/RDS", "CPUUtilization", "DBInstanceIdentifier", "${Db}"]] } },
              { "type": "metric", "x": 16, "y": 7, "width": 8, "height": 6,
                "properties": { "title": "External health check", "region": "${AWS::Region}", "period": 300,
                  "metrics": [["Nordvik/Portal", "PortalAvailable", { "stat": "Minimum" }],
                              ["Nordvik/Portal", "ResponseTimeMs", { "stat": "Average", "yAxis": "right" }]] } },
              { "type": "alarm", "x": 0, "y": 13, "width": 24, "height": 4,
                "properties": { "title": "Alarms", "alarms": [
                  "${WebCpuHighAlarm.Arn}", "${WebMemoryHighAlarm.Arn}", "${WebDiskHighAlarm.Arn}",
                  "${DbCpuHighAlarm.Arn}", "${DbStorageLowAlarm.Arn}", "${DbMemoryLowAlarm.Arn}",
                  "${AlbUnhealthyHostsAlarm.Arn}", "${PortalDownAlarm.Arn}", "${AdminExposedAlarm.Arn}",
                  "${BackupStaleAlarm.Arn}", "${PhpFatalAlarm.Arn}" ] } },
              { "type": "log", "x": 0, "y": 17, "width": 24, "height": 6,
                "properties": { "title": "Latest web server errors", "region": "${AWS::Region}",
                  "query": "SOURCE '/${ProjectName}/web/httpd-error' | SOURCE '/${ProjectName}/web/php-error' | fields @timestamp, @logStream, @message | sort @timestamp desc | limit 50" } }
            ]
          }
        - Asg:
            Fn::ImportValue: !Sub ${ProjectName}-WebAsgName
          Alb:
            Fn::ImportValue: !Sub ${ProjectName}-AlbFullName
          Tg:
            Fn::ImportValue: !Sub ${ProjectName}-TargetGroupFullName
          Db:
            Fn::ImportValue: !Sub ${ProjectName}-DbInstanceId

Outputs:
  DashboardUrl:
    Value: !Sub https://${AWS::Region}.console.aws.amazon.com/cloudwatch/home?region=${AWS::Region}#dashboards:name=${ProjectName}-operations
  HealthCheckFunctionName:
    Value: !Ref HealthCheckFunction
  BackupCheckFunctionName:
    Value: !Ref BackupCheckFunction
```

### *__V49_07-github-oidc.yaml__*

```yaml
AWSTemplateFormatVersion: "2010-09-09"
Description: >-
  Nordvik Fastigheter AB - tenant portal. Stack 07 (CI/CD identity, optional):
  lets GitHub Actions in the Nordvik repository deploy the CloudFormation stacks through OpenID Connect,
  so no long-lived AWS access keys are stored in GitHub.

Parameters:
  ProjectName:
    Type: String
    Default: nordvik
  GitHubOwner:
    Type: String
    Default: 03timnor
    Description: GitHub user or organisation that owns the repository.
  GitHubRepo:
    Type: String
    Default: AWS_MOV25
    Description: Repository name (without owner).
  GitHubOwnerId:
    Type: String
    Default: "318544287"
    AllowedPattern: "^$|^[0-9]+$"
    Description: >-
      Numeric GitHub ID of the owner. GitHub puts it in the token subject
      (repo:OWNER@OWNER_ID/REPO@REPO_ID:...). Pinning the IDs means a deleted and re-created
      repository with the same name can never use this role. Empty = name-only subject.
  GitHubRepoId:
    Type: String
    Default: "1418507376"
    AllowedPattern: "^$|^[0-9]+$"
    Description: Numeric GitHub ID of the repository (see GitHubOwnerId).
  CreateOidcProvider:
    Type: String
    Default: "true"
    AllowedValues: ["true", "false"]
    Description: false if the account already has the token.actions.githubusercontent.com provider.

Conditions:
  CreateProvider: !Equals [!Ref CreateOidcProvider, "true"]
  UseImmutableIds: !And
    - !Not [!Equals [!Ref GitHubOwnerId, ""]]
    - !Not [!Equals [!Ref GitHubRepoId, ""]]

Resources:
  GitHubOidcProvider:
    Type: AWS::IAM::OIDCProvider
    Condition: CreateProvider
    Properties:
      Url: https://token.actions.githubusercontent.com
      ClientIdList: [sts.amazonaws.com]
      ThumbprintList:
        - 6938fd4d98bab03faadb97b34396831e3780aea1
        - 1c58a3a8518e8759bf075b76b750d4f2df264fcd

  GitHubDeployRole:
    Type: AWS::IAM::Role
    Properties:
      RoleName: !Sub ${ProjectName}-github-deploy-role
      Description: GitHub Actions - deploy the Nordvik CloudFormation stacks from the main branch / production environment only
      MaxSessionDuration: 7200   # a full deploy (RDS Multi-AZ) or destroy can take 40+ minutes
      AssumeRolePolicyDocument:
        Version: "2012-10-17"
        Statement:
          - Effect: Allow
            Principal:
              Federated: !If
                - CreateProvider
                - !Ref GitHubOidcProvider
                - !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:oidc-provider/token.actions.githubusercontent.com
            Action: sts:AssumeRoleWithWebIdentity
            Condition:
              StringEquals:
                token.actions.githubusercontent.com:aud: sts.amazonaws.com
                # Only the main branch or the protected "production" environment of this exact repository
                token.actions.githubusercontent.com:sub: !If
                  - UseImmutableIds
                  - - !Sub repo:${GitHubOwner}@${GitHubOwnerId}/${GitHubRepo}@${GitHubRepoId}:ref:refs/heads/main
                    - !Sub repo:${GitHubOwner}@${GitHubOwnerId}/${GitHubRepo}@${GitHubRepoId}:environment:production
                  - - !Sub repo:${GitHubOwner}/${GitHubRepo}:ref:refs/heads/main
                    - !Sub repo:${GitHubOwner}/${GitHubRepo}:environment:production
      ManagedPolicyArns:
        - !Sub arn:${AWS::Partition}:iam::aws:policy/PowerUserAccess
      Policies:
        - PolicyName: manage-nordvik-iam-for-stacks
          PolicyDocument:
            Version: "2012-10-17"
            Statement:
              - Sid: ProjectIamResourcesOnly
                Effect: Allow
                Action: iam:*
                Resource:
                  - !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:role/${ProjectName}-*
                  - !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:instance-profile/${ProjectName}-*
                  - !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:policy/${ProjectName}-*
                  - !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:group/${ProjectName}-*
              - Sid: ReadIam
                Effect: Allow
                Action: [iam:Get*, iam:List*, iam:SimulatePrincipalPolicy, iam:CreateServiceLinkedRole]
                Resource: "*"
              - Sid: CannotChangeItsOwnTrust
                Effect: Deny
                Action: [iam:UpdateAssumeRolePolicy, iam:DeleteRole, iam:PutRolePolicy, iam:AttachRolePolicy]
                Resource: !Sub arn:${AWS::Partition}:iam::${AWS::AccountId}:role/${ProjectName}-github-deploy-role
              - Sid: DeployOnlyInSweden
                Effect: Deny
                NotAction: [iam:*, sts:*, budgets:*, cloudfront:*, route53:*, wafv2:*, acm:*, s3:ListAllMyBuckets]
                # The account-wide budget stack (V49_08) is the only thing allowed in us-east-1
                NotResource:
                  - !Sub arn:${AWS::Partition}:cloudformation:us-east-1:${AWS::AccountId}:stack/${ProjectName}-budget/*
                  - !Sub arn:${AWS::Partition}:cloudformation:us-east-1:${AWS::AccountId}:changeSet/*
                Condition:
                  StringNotEquals:
                    aws:RequestedRegion: eu-north-1

Outputs:
  GitHubDeployRoleArn:
    Description: Save as the repository variable AWS_DEPLOY_ROLE_ARN in GitHub
    Value: !GetAtt GitHubDeployRole.Arn
```

### *__V49_08-budget.yaml__*

```yaml
AWSTemplateFormatVersion: "2010-09-09"
Description: >-
  Nordvik Fastigheter AB - tenant portal. Stack 08 (cost control):
  monthly cost budget with e-mail alerts (requirement - max 120 USD/month).
  AWS Budgets is a global, account-wide service and its CloudFormation resource is only
  available in us-east-1, so this stack is deployed there. It stores no Nordvik data.

Metadata:
  cfn-lint:
    config:
      regions: [us-east-1]

Parameters:
  ProjectName:
    Type: String
    Default: nordvik
    AllowedPattern: "^[a-z][a-z0-9-]{1,20}$"
  AlertEmail:
    Type: String
    AllowedPattern: "^[^@\\s]+@[^@\\s]+\\.[^@\\s]+$"
    Description: Operations e-mail that receives the budget alerts.
  MonthlyBudgetUsd:
    Type: Number
    Default: 120
    MinValue: 1
    Description: Maximum monthly operating cost in USD.

Resources:
  MonthlyBudget:
    Type: AWS::Budgets::Budget
    Properties:
      Budget:
        BudgetName: !Sub ${ProjectName}-monthly-budget
        BudgetType: COST
        TimeUnit: MONTHLY
        BudgetLimit:
          Amount: !Ref MonthlyBudgetUsd
          Unit: USD
      NotificationsWithSubscribers:
        - Notification:
            NotificationType: ACTUAL
            ComparisonOperator: GREATER_THAN
            Threshold: 50
            ThresholdType: PERCENTAGE
          Subscribers:
            - { SubscriptionType: EMAIL, Address: !Ref AlertEmail }
        - Notification:
            NotificationType: ACTUAL
            ComparisonOperator: GREATER_THAN
            Threshold: 80
            ThresholdType: PERCENTAGE
          Subscribers:
            - { SubscriptionType: EMAIL, Address: !Ref AlertEmail }
        - Notification:
            NotificationType: FORECASTED
            ComparisonOperator: GREATER_THAN
            Threshold: 100
            ThresholdType: PERCENTAGE
          Subscribers:
            - { SubscriptionType: EMAIL, Address: !Ref AlertEmail }

Outputs:
  BudgetName:
    Value: !Ref MonthlyBudget
```

### *__V49_lib.sh__*

```bash
#!/usr/bin/env bash
# shellcheck disable=SC2034  # variables here are used by the scripts that source this file
# Shared helpers for the Nordvik deployment scripts. Sourced, not executed.

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
INFRA_DIR="$ROOT_DIR/infra"
CONFIG_FILE="${CONFIG_FILE:-$ROOT_DIR/config/nordvik.env}"

# Load settings: config file first, then environment variables win (used by GitHub Actions)
if [[ -f "$CONFIG_FILE" ]]; then
  set -a
  # shellcheck disable=SC1090
  source "$CONFIG_FILE"
  set +a
fi

AWS_REGION="${AWS_REGION:-eu-north-1}"
PROJECT="${PROJECT:-nordvik}"
BUCKET_SUFFIX="${BUCKET_SUFFIX:-03timnor-01}"
MONTHLY_BUDGET_USD="${MONTHLY_BUDGET_USD:-120}"
ENABLE_CLOUDTRAIL="${ENABLE_CLOUDTRAIL:-true}"
INSTANCE_TYPE="${INSTANCE_TYPE:-t3.micro}"
MIN_SIZE="${MIN_SIZE:-2}"
MAX_SIZE="${MAX_SIZE:-6}"
MONTH_END_MIN_SIZE="${MONTH_END_MIN_SIZE:-4}"
WORDPRESS_VERSION="${WORDPRESS_VERSION:-latest}"
DB_MULTI_AZ="${DB_MULTI_AZ:-true}"
DB_INSTANCE_CLASS="${DB_INSTANCE_CLASS:-db.t4g.micro}"
DB_BACKUP_RETENTION_DAYS="${DB_BACKUP_RETENTION_DAYS:-1}"
NAT_TYPE="${NAT_TYPE:-Instance}"
NAT_INSTANCE_TYPE="${NAT_INSTANCE_TYPE:-t4g.micro}"
ENABLE_WAF="${ENABLE_WAF:-false}"
REQUIRE_MFA="${REQUIRE_MFA:-true}"
CERTIFICATE_ARN="${CERTIFICATE_ARN:-}"
DOMAIN_NAME="${DOMAIN_NAME:-}"
CONSULTANT_ACCOUNT_ID="${CONSULTANT_ACCOUNT_ID:-}"
CONSULTANT_EXTERNAL_ID="${CONSULTANT_EXTERNAL_ID:-}"
GITHUB_OWNER="${GITHUB_OWNER:-03timnor}"
GITHUB_REPO="${GITHUB_REPO:-AWS_MOV25}"
GITHUB_OWNER_ID="${GITHUB_OWNER_ID:-318544287}"
GITHUB_REPO_ID="${GITHUB_REPO_ID:-1418507376}"
CREATE_OIDC_PROVIDER="${CREATE_OIDC_PROVIDER:-true}"
export AWS_REGION AWS_DEFAULT_REGION="$AWS_REGION"

# Stack order matters: later stacks import outputs from earlier ones
# budget is account-wide and lives in us-east-1 (the only region with AWS::Budgets::Budget)
STACK_ORDER=(budget foundation network security data iam app monitoring)
BUDGET_REGION=us-east-1

template_for() {
  case "$1" in
    foundation) echo V49_00-foundation.yaml ;;
    network)    echo V49_01-network.yaml ;;
    security)   echo V49_02-security.yaml ;;
    data)       echo V49_03-data.yaml ;;
    iam)        echo V49_04-iam.yaml ;;
    app)        echo V49_05-app.yaml ;;
    monitoring) echo V49_06-monitoring.yaml ;;
    github)     echo V49_07-github-oidc.yaml ;;
    budget)     echo V49_08-budget.yaml ;;
    *) return 1 ;;
  esac
}

info()  { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
ok()    { printf '\033[1;32m[ OK ]\033[0m %s\n' "$*"; }
warn()  { printf '\033[1;33m[WARN]\033[0m %s\n' "$*"; }
fail()  { printf '\033[1;31m[FAIL]\033[0m %s\n' "$*"; }
die()   { fail "$*"; exit 1; }

stack_name() { echo "$PROJECT-$1"; }

# Region each stack is deployed to
region_for() { if [[ "$1" == "budget" ]]; then echo "$BUDGET_REGION"; else echo "$AWS_REGION"; fi; }

# stack_output <stack-key> <OutputKey>
stack_output() {
  aws cloudformation describe-stacks --stack-name "$(stack_name "$1")" \
    --query "Stacks[0].Outputs[?OutputKey=='$2'].OutputValue | [0]" --output text 2>/dev/null
}

# Detect the caller's public IP for the lab admin CIDR
detect_admin_cidr() {
  local ip
  ip="$(curl -fsS --max-time 10 https://checkip.amazonaws.com | tr -d '[:space:]')" || return 1
  [[ "$ip" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] || return 1
  echo "$ip/32"
}

resolve_admin_cidr() {
  if [[ -z "${ADMIN_CIDR:-}" ]]; then
    ADMIN_CIDR="$(detect_admin_cidr)" || die "Could not detect your public IP - set ADMIN_CIDR in $CONFIG_FILE"
    info "ADMIN_CIDR not set - using your current public IP: $ADMIN_CIDR"
  fi
  export ADMIN_CIDR
}

require_cli() {
  command -v aws >/dev/null || die "AWS CLI v2 is required"
  aws sts get-caller-identity >/dev/null 2>&1 || die "No valid AWS credentials (run aws configure / aws sso login)"
}

# Web server instance IDs that are InService in the Auto Scaling group
web_instance_ids() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$PROJECT-web-asg" \
    --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'].InstanceId" --output text
}

# Web servers that are healthy behind the load balancer. Auto Scaling reports a server as InService as soon
# as it starts, before the bootstrap has finished; a healthy target has finished it (EFS mounted, WordPress up).
# Tests that run commands on a server use this, so they never pick a half-built one.
healthy_instance_ids() {
  local tg
  tg="$(aws elbv2 describe-target-groups --names "$PROJECT-web-tg" --query 'TargetGroups[0].TargetGroupArn' --output text)"
  aws elbv2 describe-target-health --target-group-arn "$tg" \
    --query "TargetHealthDescriptions[?TargetHealth.State=='healthy'].Target.Id" --output text
}

# run_on_instance <instance-id> <shell script> - runs via SSM Run Command and prints the output.
# The script is base64-encoded so quotes, pipes and $ survive the trip unchanged.
run_on_instance() {
  local id="$1" encoded command_id status=Pending
  encoded="$(printf '%s\n' "$2" | base64 | tr -d '\n')"
  command_id="$(aws ssm send-command --instance-ids "$id" --document-name AWS-RunShellScript \
    --comment "nordvik script" --parameters "commands=[\"echo $encoded | base64 -d | bash\"]" \
    --query Command.CommandId --output text)"
  for _ in $(seq 1 60); do
    sleep 5
    status="$(aws ssm get-command-invocation --command-id "$command_id" --instance-id "$id" \
      --query Status --output text 2>/dev/null || echo Pending)"
    case "$status" in Success|Failed|Cancelled|TimedOut) break ;; esac
  done
  aws ssm get-command-invocation --command-id "$command_id" --instance-id "$id" \
    --query '[StandardOutputContent, StandardErrorContent]' --output text
  [[ "$status" == "Success" ]]
}
```

### *__V49_deploy.sh__*

```bash
#!/usr/bin/env bash
# Deploys (creates or updates) the Nordvik tenant portal from the CloudFormation templates in infra/.
#
# Usage:
#   scripts/V49_deploy.sh                 # all stacks in dependency order (08 budget, then 00 -> 06)
#   scripts/V49_deploy.sh app monitoring  # only the named stacks
#   scripts/V49_deploy.sh github          # optional GitHub Actions OIDC role (stack 07)
#
# Settings come from config/nordvik.env (see config/nordvik.env.example) or environment variables.
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"

require_cli
[[ -n "${ALERT_EMAIL:-}" && "$ALERT_EMAIL" != "you@example.com" ]] || die "Set ALERT_EMAIL in $CONFIG_FILE"
resolve_admin_cidr

# Parameters for each stack - only what differs from the template defaults
stack_parameters() {
  case "$1" in
    foundation)
      echo "ProjectName=$PROJECT AlertEmail=$ALERT_EMAIL BucketSuffix=$BUCKET_SUFFIX EnableCloudTrail=$ENABLE_CLOUDTRAIL" ;;
    budget)
      echo "ProjectName=$PROJECT AlertEmail=$ALERT_EMAIL MonthlyBudgetUsd=$MONTHLY_BUDGET_USD" ;;
    network)
      echo "ProjectName=$PROJECT NatType=$NAT_TYPE NatInstanceType=$NAT_INSTANCE_TYPE" ;;
    security)
      echo "ProjectName=$PROJECT" ;;
    data)
      echo "ProjectName=$PROJECT BucketSuffix=$BUCKET_SUFFIX DbMultiAZ=$DB_MULTI_AZ DbInstanceClass=$DB_INSTANCE_CLASS" \
           "DbBackupRetentionDays=$DB_BACKUP_RETENTION_DAYS" ;;
    iam)
      echo "ProjectName=$PROJECT AdminCidr=$ADMIN_CIDR RequireMfa=$REQUIRE_MFA ConsultantAccountId=$CONSULTANT_ACCOUNT_ID" \
           "ConsultantExternalId=$CONSULTANT_EXTERNAL_ID" ;;
    app)
      echo "ProjectName=$PROJECT AdminCidr=$ADMIN_CIDR AlertEmail=$ALERT_EMAIL InstanceType=$INSTANCE_TYPE" \
           "MinSize=$MIN_SIZE MaxSize=$MAX_SIZE MonthEndMinSize=$MONTH_END_MIN_SIZE" \
           "WordPressVersion=$WORDPRESS_VERSION EnableWaf=$ENABLE_WAF" \
           "CertificateArn=$CERTIFICATE_ARN DomainName=$DOMAIN_NAME" ;;
    monitoring)
      # Passed explicitly: "cloudformation deploy" keeps a stack's previous parameter values,
      # so a changed template default alone would never reach an existing stack.
      echo "ProjectName=$PROJECT DbFreeMemoryThresholdBytes=${DB_FREE_MEMORY_THRESHOLD_BYTES:-67108864}" ;;
    github)
      echo "ProjectName=$PROJECT GitHubOwner=$GITHUB_OWNER GitHubRepo=$GITHUB_REPO CreateOidcProvider=$CREATE_OIDC_PROVIDER" \
           "GitHubOwnerId=$GITHUB_OWNER_ID GitHubRepoId=$GITHUB_REPO_ID" ;;
  esac
}

deploy_stack() {
  local key="$1" template name
  template="$INFRA_DIR/$(template_for "$key")" || die "Unknown stack: $key"
  name="$(stack_name "$key")"
  info "Deploying $name ($(basename "$template")) in $(region_for "$key")"

  # A stack whose first creation failed is stuck in ROLLBACK_COMPLETE and cannot be updated - remove it first
  local status
  status="$(aws cloudformation describe-stacks --region "$(region_for "$key")" --stack-name "$name" \
    --query 'Stacks[0].StackStatus' --output text 2>/dev/null || true)"
  if [[ "$status" == "ROLLBACK_COMPLETE" ]]; then
    warn "$name is in ROLLBACK_COMPLETE after a failed first create - deleting it before retrying"
    aws cloudformation delete-stack --region "$(region_for "$key")" --stack-name "$name"
    aws cloudformation wait stack-delete-complete --region "$(region_for "$key")" --stack-name "$name"
  fi

  # The backup bucket has DeletionPolicy Retain, so a failed first create of the data stack leaves it
  # behind and the next attempt fails with "already exists". Remove it only if it is empty.
  if [[ "$key" == "data" && ( -z "$status" || "$status" == "ROLLBACK_COMPLETE" ) ]]; then
    local bucket="$PROJECT-backup-$BUCKET_SUFFIX" objects
    if aws s3api head-bucket --bucket "$bucket" >/dev/null 2>&1; then
      objects="$(aws s3api list-object-versions --bucket "$bucket" --no-paginate --max-keys 1 \
        --query 'length(not_null(Versions, `[]`))' --output text 2>/dev/null || echo 1)"
      if [[ "$objects" == "0" ]]; then
        warn "Removing empty bucket $bucket left behind by an earlier failed attempt"
        aws s3api delete-bucket --bucket "$bucket"
      else
        die "Bucket $bucket already exists and is not empty - change BUCKET_SUFFIX or empty it first"
      fi
    fi
  fi

  # shellcheck disable=SC2046
  aws cloudformation deploy \
    --region "$(region_for "$key")" \
    --stack-name "$name" \
    --template-file "$template" \
    --capabilities CAPABILITY_NAMED_IAM \
    --no-fail-on-empty-changeset \
    --parameter-overrides $(stack_parameters "$key") \
    --tags Project="$PROJECT" Company="Nordvik Fastigheter AB" Owner=03timnor ManagedBy=CloudFormation Stack="$key"
  ok "$name is up to date"
}

if [[ $# -gt 0 ]]; then
  STACKS=("$@")
else
  STACKS=("${STACK_ORDER[@]}")
fi

info "Region: $AWS_REGION   Project: $PROJECT   Admin network: $ADMIN_CIDR"
for key in "${STACKS[@]}"; do
  deploy_stack "$key"
done

echo
ok "Deployment finished"
PORTAL_URL="$(stack_output app PortalUrl || true)"
[[ -n "$PORTAL_URL" && "$PORTAL_URL" != "None" ]] && info "Portal:     $PORTAL_URL"
DASHBOARD="$(stack_output monitoring DashboardUrl || true)"
[[ -n "$DASHBOARD" && "$DASHBOARD" != "None" ]] && info "Dashboard:  $DASHBOARD"
info "Remember to confirm the SNS subscription e-mail sent to $ALERT_EMAIL"
info "Verify the environment with: scripts/V49_verify.sh"
```

### *__V49_validate.sh__*

```bash
#!/usr/bin/env bash
# Static checks before deploying: cfn-lint (if installed), CloudFormation syntax validation
# against the AWS API, and shellcheck for the scripts. Used locally and by GitHub Actions.
#
# Usage: scripts/V49_validate.sh [--offline]   (--offline skips the AWS API validation)
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"

OFFLINE=false
[[ "${1:-}" == "--offline" ]] && OFFLINE=true
ERRORS=0

if command -v cfn-lint >/dev/null; then
  info "cfn-lint"
  # The budget template targets us-east-1 (see V49_08-budget.yaml); everything else eu-north-1
  mapfile -t REGIONAL < <(find "$INFRA_DIR" -name '*.yaml' ! -name 'V49_08-budget.yaml' | sort)
  if cfn-lint --regions "$AWS_REGION" -- "${REGIONAL[@]}" \
     && cfn-lint --regions "$BUDGET_REGION" -- "$INFRA_DIR/V49_08-budget.yaml"; then
    ok "cfn-lint passed"
  else
    ERRORS=$((ERRORS + 1))
  fi
else
  warn "cfn-lint not installed (pip install cfn-lint) - skipped"
fi

if [[ "$OFFLINE" == "false" ]]; then
  for template in "$INFRA_DIR"/*.yaml; do
    if aws cloudformation validate-template --region "$AWS_REGION" --template-body "file://$template" >/dev/null; then
      ok "valid: $(basename "$template")"
    else
      fail "invalid: $(basename "$template")"; ERRORS=$((ERRORS + 1))
    fi
  done
fi

if command -v shellcheck >/dev/null; then
  info "shellcheck"
  # -x/-P follow "source" of V49_lib.sh; info/style notes are shown but do not fail the build
  if shellcheck -x -P SCRIPTDIR --severity=warning "$ROOT_DIR"/scripts/*.sh; then
    ok "shellcheck passed"
  else
    ERRORS=$((ERRORS + 1))
  fi
else
  warn "shellcheck not installed - skipped"
fi

for script in "$ROOT_DIR"/scripts/*.sh; do
  bash -n "$script" || { fail "syntax error in $script"; ERRORS=$((ERRORS + 1)); }
done

if [[ "$ERRORS" -eq 0 ]]; then
  ok "All validations passed"
else
  die "$ERRORS validation step(s) failed"
fi
```

### *__V49_verify.sh__*

```bash
#!/usr/bin/env bash
# Verifies the deployed Nordvik environment against the requirements and writes a Markdown report
# (docs/verification-<date>.md) that can be used directly in the documentation.
#
# Usage: scripts/V49_verify.sh [--skip-instance-tests]
set -uo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

SKIP_INSTANCE_TESTS=false
[[ "${1:-}" == "--skip-instance-tests" ]] && SKIP_INSTANCE_TESTS=true

REPORT_DIR="$ROOT_DIR/docs"
REPORT="$REPORT_DIR/verification-$(date +%Y-%m-%d).md"
ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"
# In GitHub Actions (public repository) the account ID is redacted from the report
SHOWN_ACCOUNT="$ACCOUNT_ID"; RUN_BY="local"
if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then SHOWN_ACCOUNT="(redacted)"; RUN_BY="GitHub Actions"; fi
mkdir -p "$REPORT_DIR"
PASS=0; FAILED=0

{
  echo "# Verification report - Nordvik tenant portal"
  echo
  echo "Run: $(date '+%Y-%m-%d %H:%M %Z')  |  Region: $AWS_REGION  |  Account: $SHOWN_ACCOUNT  |  Run by: $RUN_BY"
  echo
  echo "| Part | Check | Result | Details |"
  echo "|---|---|---|---|"
} > "$REPORT"

# check <part> <description> <command...> - the command must exit 0 to pass; its stdout becomes the detail
check() {
  local part="$1" desc="$2" out
  shift 2
  if out="$("$@" 2>&1)"; then
    ok "[$part] $desc ${out:+- $out}"; PASS=$((PASS + 1))
    echo "| $part | $desc | PASS | ${out//|/\/} |" >> "$REPORT"
  else
    fail "[$part] $desc ${out:+- $out}"; FAILED=$((FAILED + 1))
    echo "| $part | $desc | **FAIL** | ${out//|/\/} |" >> "$REPORT"
  fi
}

# ---------------------------------------------------------------------------- helpers
stacks_complete() {
  local key status
  for key in "${STACK_ORDER[@]}"; do
    status="$(aws cloudformation describe-stacks --region "$(region_for "$key")" --stack-name "$(stack_name "$key")" --query 'Stacks[0].StackStatus' --output text 2>/dev/null)"
    [[ "$status" == *_COMPLETE && "$status" != *ROLLBACK* && "$status" != DELETE* ]] || { echo "$key=$status"; return 1; }
  done
  echo "${#STACK_ORDER[@]} stacks complete"
}
http_status() { curl -s -o /dev/null -w '%{http_code}' --max-time 15 "$1"; }
expect_status() { local s; s="$(http_status "$1")"; echo "HTTP $s"; [[ " $2 " == *" $s "* ]]; }
db_attr() { aws rds describe-db-instances --db-instance-identifier "$PROJECT-db" --query "DBInstances[0].$1" --output text; }
expect_db() { local v; v="$(db_attr "$1")"; echo "$1=$v"; [[ "$v" == "$2" ]]; }
data_has_no_internet_route() {
  local rt
  rt="$(aws ec2 describe-route-tables --filters "Name=tag:Name,Values=$PROJECT-data-rt" \
    --query "RouteTables[0].Routes[?DestinationCidrBlock=='0.0.0.0/0'] | length(@)" --output text)"
  echo "default routes in data tier: $rt"; [[ "$rt" == "0" ]]
}
web_instances_private() {
  local ids pub
  ids="$(web_instance_ids)"; [[ -n "$ids" ]] || { echo "no instances"; return 1; }
  # shellcheck disable=SC2086
  pub="$(aws ec2 describe-instances --instance-ids $ids --query 'Reservations[].Instances[].PublicIpAddress' --output text)"
  echo "public IPs: ${pub:-none}"; [[ -z "$pub" || "$pub" == "None" ]]
}
web_instances_multi_az() {
  local azs
  azs="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$PROJECT-web-asg" \
    --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'].AvailabilityZone" --output text | tr '\t' '\n' | sort -u | tr '\n' ' ')"
  echo "AZs: $azs"; [[ "$(wc -w <<<"$azs")" -ge 2 ]]
}
imdsv2_required() {
  local ids v
  ids="$(web_instance_ids)"
  # shellcheck disable=SC2086
  v="$(aws ec2 describe-instances --instance-ids $ids --query 'Reservations[].Instances[].MetadataOptions.HttpTokens' --output text | tr '\t' ' ')"
  echo "HttpTokens: $v"; [[ "$v" != *optional* ]]
}
no_ssh_or_open_backend() {
  local open
  open="$(aws ec2 describe-security-groups --filters "Name=group-name,Values=$PROJECT-*" \
    --query "SecurityGroups[?GroupName!='$PROJECT-alb-sg'].IpPermissions[?FromPort==\`22\` || IpRanges[?CidrIp=='0.0.0.0/0']][]" --output text)"
  echo "${open:-no port 22 and no 0.0.0.0/0 ingress behind the ALB}"; [[ -z "$open" ]]
}
healthy_targets() {
  local tg n
  tg="$(aws elbv2 describe-target-groups --names "$PROJECT-web-tg" --query 'TargetGroups[0].TargetGroupArn' --output text)"
  n="$(aws elbv2 describe-target-health --target-group-arn "$tg" --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text)"
  echo "healthy targets: $n"; [[ "$n" -ge 2 ]]
}
bucket_locked_down() {
  local b pab ver
  b="$(stack_output data BackupBucketName)"
  pab="$(aws s3api get-public-access-block --bucket "$b" --query 'PublicAccessBlockConfiguration.[BlockPublicAcls,BlockPublicPolicy,IgnorePublicAcls,RestrictPublicBuckets]' --output text)"
  ver="$(aws s3api get-bucket-versioning --bucket "$b" --query Status --output text)"
  echo "$b public-block=[$pab] versioning=$ver"; [[ "$pab" == $'True\tTrue\tTrue\tTrue' && "$ver" == "Enabled" ]]
}
lifecycle_30_days() {
  local b days
  b="$(stack_output data BackupBucketName)"
  days="$(aws s3api get-bucket-lifecycle-configuration --bucket "$b" --query "Rules[?ID=='expire-db-dumps-after-30-days'].Expiration.Days" --output text)"
  echo "db dumps expire after $days days"; [[ "$days" == "30" ]]
}
simulate() { # simulate <role-name> <action> <resource> <expected allowed|explicitDeny|implicitDeny>
  local arn d
  arn="$(aws iam get-role --role-name "$1" --query Role.Arn --output text)"
  d="$(aws iam simulate-principal-policy --policy-source-arn "$arn" --action-names "$2" --resource-arns "$3" \
    --context-entries "ContextKeyName=aws:RequestedRegion,ContextKeyValues=$AWS_REGION,ContextKeyType=string" \
    --query 'EvaluationResults[0].EvalDecision' --output text)"
  echo "$1 $2 -> $d"; [[ "$d" == "$4" || ( "$4" == "denied" && "$d" != "allowed" ) ]]
}
metric_exists() {
  local n
  n="$(aws cloudwatch list-metrics --namespace "$1" --metric-name "$2" \
    --dimensions "Name=AutoScalingGroupName,Value=$PROJECT-web-asg" --query 'length(Metrics)' --output text)"
  echo "$1/$2 series: $n"; [[ "$n" -ge 1 ]]
}
alarm_exists() { local s; s="$(aws cloudwatch describe-alarms --alarm-names "$1" --query 'MetricAlarms[0].StateValue' --output text)"; echo "state $s"; [[ "$s" != "None" ]]; }
sns_confirmed() {
  local arn pending
  arn="$(stack_output foundation OpsAlertTopicArn)"
  pending="$(aws sns list-subscriptions-by-topic --topic-arn "$arn" --query "Subscriptions[?SubscriptionArn=='PendingConfirmation'] | length(@)" --output text)"
  echo "unconfirmed subscriptions: $pending"; [[ "$pending" == "0" ]]
}
budget_exists() {
  local amount
  amount="$(aws budgets describe-budget --account-id "$(aws sts get-caller-identity --query Account --output text)" \
    --budget-name "$PROJECT-monthly-budget" --query 'Budget.BudgetLimit.Amount' --output text)"
  echo "limit $amount USD"; [[ -n "$amount" ]]
}
on_instance() { local id; id="$(healthy_instance_ids | awk '{print $1}')"; [[ -n "$id" ]] || { echo "no healthy server"; return 1; }; run_on_instance "$id" "$1"; }

# ---------------------------------------------------------------------------- checks
PORTAL_URL="$(stack_output app PortalUrl)"
BUCKET="$(stack_output data BackupBucketName)"
BUCKET_ARN="arn:aws:s3:::$BUCKET"
MY_IP="$(detect_admin_cidr || echo unknown)"

check "IaC" "All CloudFormation stacks deployed" stacks_complete
check "IaC" "Region is eu-north-1 (data in Sweden)" bash -c "echo $AWS_REGION; [[ $AWS_REGION == eu-north-1 ]]"

check "D1 Compute" "Portal start page answers" expect_status "$PORTAL_URL/" "200"
check "D1 Compute" "Health endpoint answers" expect_status "$PORTAL_URL/healthz.php" "200"
check "D1 Compute" "IMDSv2 required on web servers" imdsv2_required

check "D3 Network" "wp-config.php is never served" expect_status "$PORTAL_URL/wp-config.php" "404"
check "D3 Network" "wp-admin reachable from your IP ($MY_IP) only if inside ADMIN_CIDR" expect_status "$PORTAL_URL/wp-admin/" "200 302 403"
check "D3 Network" "Web servers have no public IP" web_instances_private
check "D3 Network" "No SSH and no open ingress behind the ALB" no_ssh_or_open_backend
check "D3 Network" "Data tier has no route to the internet" data_has_no_internet_route
check "D3 Network" "Database is not publicly accessible" expect_db PubliclyAccessible False

check "D4 Storage" "Database storage encrypted" expect_db StorageEncrypted True
EXPECTED_MULTI_AZ=False; [[ "$DB_MULTI_AZ" == "true" ]] && EXPECTED_MULTI_AZ=True
check "D4 Storage" "Database Multi-AZ matches DB_MULTI_AZ=$DB_MULTI_AZ" expect_db MultiAZ "$EXPECTED_MULTI_AZ"
check "D4 Storage" "Backup bucket private and versioned" bucket_locked_down
check "D4 Storage" "Database dumps expire after 30 days" lifecycle_30_days

check "D6 Scaling" "Web servers in at least two AZs" web_instances_multi_az
check "D6 Scaling" "At least two healthy targets behind the ALB" healthy_targets

check "D2 IAM" "Web role may write backups" simulate "$PROJECT-web-role" s3:PutObject "$BUCKET_ARN/db/test" allowed
check "D2 IAM" "Web role may NOT delete backups" simulate "$PROJECT-web-role" s3:DeleteObject "$BUCKET_ARN/db/test" denied
check "D2 IAM" "Consultant may list instances" simulate "$PROJECT-consultant-readonly" ec2:DescribeInstances "*" allowed
check "D2 IAM" "Consultant may read logs" simulate "$PROJECT-consultant-readonly" logs:FilterLogEvents "*" allowed
check "D2 IAM" "Consultant may NOT read backup data" simulate "$PROJECT-consultant-readonly" s3:GetObject "$BUCKET_ARN/db/test" denied
check "D2 IAM" "Consultant may NOT stop instances" simulate "$PROJECT-consultant-readonly" ec2:StopInstances "*" denied
check "D2 IAM" "IT operations may manage instances" simulate "$PROJECT-it-ops-admin" ec2:StopInstances "*" allowed

check "D7 Monitoring" "Memory metric from CloudWatch agent" metric_exists CWAgent mem_available_percent
check "D7 Monitoring" "Disk metric from CloudWatch agent" metric_exists CWAgent disk_used_percent
for alarm in web-cpu-high web-memory-high web-disk-high db-cpu-high db-disk-high portal-unavailable backup-stale; do
  check "D7 Monitoring" "Alarm $PROJECT-$alarm exists" alarm_exists "$PROJECT-$alarm"
done
check "D7 Monitoring" "Alert e-mail subscription confirmed" sns_confirmed
check "Cost" "Monthly budget with alerts" budget_exists

if [[ "$SKIP_INSTANCE_TESTS" == "false" ]]; then
  check "D2 IAM" "No access keys on the server (instance role in use)" \
    on_instance "test ! -e /root/.aws/credentials && aws sts get-caller-identity --query Arn --output text"
  check "D4 Storage" "EFS mounted on the server" on_instance "mountpoint /mnt/efs && df -h /mnt/efs | tail -1"
  check "D2 IAM" "Server can write to the backup bucket" \
    on_instance "echo verify | aws s3 cp - s3://$BUCKET/files/verify/write-test.txt && echo write-ok"
  check "D2 IAM" "Server can NOT delete from the backup bucket" \
    on_instance "aws s3 rm s3://$BUCKET/files/verify/write-test.txt 2>&1 | grep -q AccessDenied && echo delete-denied"
fi

{
  echo
  echo "**Summary:** $PASS passed, $FAILED failed."
} >> "$REPORT"
echo
if [[ "${GITHUB_ACTIONS:-}" == "true" ]]; then
  sed -i "s/$ACCOUNT_ID/************/g" "$REPORT"
fi
info "Report written to ${REPORT#"$ROOT_DIR"/}"
if [[ "$FAILED" -eq 0 ]]; then
  ok "All $PASS checks passed"
else
  fail "$FAILED of $((PASS + FAILED)) checks failed"
  exit 1
fi
```

### *__V49_resilience-test.sh__*

```bash
#!/usr/bin/env bash
# Runs the behaviour tests against the deployed environment and writes one Markdown report
# (docs/resilience-<date>.md). Unlike V49_verify.sh these tests CHANGE the environment on purpose:
# they create load, stress a server, terminate servers and can fail over the database.
#
# Usage: scripts/V49_resilience-test.sh <all|backup|alarms|load|self-healing|az-failure> [--with-db-failover]
#
#   backup      run the backup now and check it reached S3                       ~2 min
#   alarms      stress CPU, memory and disk; wait for all three alarms (e-mails)  ~10-15 min
#   load        month-end peak (120 real visitors) + stress until it scales out   ~22 min
#   self-healing crash Apache (systemd restarts it) + failing server replaced     ~10-15 min
#   az-failure  lose one AZ (optionally also fail over the database)              ~15-30 min
#   all         everything above, then a full V49_verify.sh                       ~80-100 min
set -uo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

TEST="${1:-}"
DB_FLAG="${2:-}"
SCRIPTS="$(dirname "$0")"
[[ "$TEST" =~ ^(all|backup|alarms|load|self-healing|az-failure)$ ]] || die "Usage: $0 all|backup|alarms|load|self-healing|az-failure [--with-db-failover]"

mkdir -p "$ROOT_DIR/docs"
RESULT_FILE="$ROOT_DIR/docs/resilience-$(date +%Y-%m-%d-%H%M).md"
export RESULT_FILE
{
  echo "# Resilience test report - Nordvik tenant portal"
  echo
  echo "Run: $(date '+%Y-%m-%d %H:%M %Z')  |  Region: $AWS_REGION  |  Test: $TEST ${DB_FLAG}"
  echo
  echo "| Area | Test | Result | Details |"
  echo "|---|---|---|---|"
} > "$RESULT_FILE"

FAILED=0
run() {
  local name="$1"; shift
  echo; info "===== $name ====="
  if "$@"; then ok "$name finished"; else fail "$name failed"; FAILED=$((FAILED + 1)); fi
}

# The environment must be healthy before anything is broken on purpose
info "Pre-check: environment healthy?"
if ! bash "$SCRIPTS/V49_verify.sh" --skip-instance-tests >/dev/null 2>&1; then
  warn "V49_verify.sh reports failures before the tests - results may be misleading"
fi

case "$TEST" in
  backup)     run "Backup" bash "$SCRIPTS/V49_backup-now.sh" ;;
  alarms)     run "Alarms" bash "$SCRIPTS/V49_alarm-test.sh" all --wait ;;
  load)
    run "Month-end peak" bash "$SCRIPTS/V49_load-test.sh" 120 10 5
    run "Scale-out (stress)" bash "$SCRIPTS/V49_load-test.sh" 120 12 0 ;;
  self-healing) run "Self-healing" bash "$SCRIPTS/V49_self-healing-test.sh" ;;
  az-failure) run "AZ failure" bash "$SCRIPTS/V49_az-failure-test.sh" $DB_FLAG ;;
  all)
    run "Backup" bash "$SCRIPTS/V49_backup-now.sh"
    run "Alarms" bash "$SCRIPTS/V49_alarm-test.sh" all --wait
    info "Letting the stressed server recover (5 min) before the load test"
    sleep 300
    run "Month-end peak" bash "$SCRIPTS/V49_load-test.sh" 120 10 5
    run "Scale-out (stress)" bash "$SCRIPTS/V49_load-test.sh" 120 12 0
    info "Letting the servers calm down (5 min) before the self-healing test"
    sleep 300
    run "Self-healing" bash "$SCRIPTS/V49_self-healing-test.sh"
    run "AZ failure" bash "$SCRIPTS/V49_az-failure-test.sh" $DB_FLAG
    info "Final full verification after all tests"
    if bash "$SCRIPTS/V49_verify.sh"; then
      echo "| Verify | All configuration checks after the tests | PASS | see verification report |" >> "$RESULT_FILE"
    else
      echo "| Verify | All configuration checks after the tests | **FAIL** | see verification report |" >> "$RESULT_FILE"
      FAILED=$((FAILED + 1))
    fi
    ;;
esac

{
  echo
  if [[ "$FAILED" -eq 0 ]]; then echo "**Summary:** all tests passed."; else echo "**Summary:** $FAILED test group(s) failed."; fi
} >> "$RESULT_FILE"
info "Report written to ${RESULT_FILE#"$ROOT_DIR"/}"
cat "$RESULT_FILE"
[[ "$FAILED" -eq 0 ]]
```

### *__V49_load-test.sh__*

```bash
#!/usr/bin/env bash
# Simulates the month-end peak (about 120 concurrent visitors) and shows how the Auto Scaling group reacts.
# Uses only curl, so it runs from any machine with bash (also from GitHub Actions).
#
# Usage: scripts/V49_load-test.sh [visitors=120] [duration-minutes=20] [think-seconds=5]
#
# Each simulated visitor loads a page, reads it for think-seconds (randomised +-50 %) and loads the next.
#
# Two modes, chosen by think-seconds:
#   think > 0  "month-end" - models real visitors. PASS = fewer than 5 % errors.
#              Scaling out is not required: if the servers cope below the CPU target, staying at the
#              minimum size is the correct (and cheapest) behaviour.
#   think = 0  "stress"    - every visitor reloads without pause, far heavier than real traffic.
#              PASS = Auto Scaling added servers. The error rate is reported for information.
#
# PASS when the group scaled out above its minimum size and fewer than 5 % of requests failed.
# With RESULT_FILE set, the result lines are appended for the test report.
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

CONCURRENCY="${1:-120}"
DURATION_MIN="${2:-20}"
THINK="${3:-5}"
URL="$(stack_output app PortalUrl)/"
ASG="$PROJECT-web-asg"
END=$(( $(date +%s) + DURATION_MIN * 60 ))
RESULTS="$(mktemp)"

START_SIZE="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query "length(AutoScalingGroups[0].Instances[?LifecycleState=='InService'])" --output text)"
MIN_GROUP_SIZE="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query "AutoScalingGroups[0].MinSize" --output text)"
MAX_SEEN="$START_SIZE"

info "Load test: $CONCURRENCY visitors (think time ${THINK}s) for $DURATION_MIN minutes against $URL"
info "Servers in service at start: $START_SIZE (minimum $MIN_GROUP_SIZE)"

worker() {
  while [[ $(date +%s) -lt $END ]]; do
    curl -s -o /dev/null -w '%{http_code} %{time_total}\n' --max-time 30 "$URL" >> "$RESULTS" || echo "000 30" >> "$RESULTS"
    if [[ "$THINK" != "0" ]]; then
      sleep "$(awk -v t="$THINK" -v r="$RANDOM" 'BEGIN { printf "%.1f", t * (0.5 + r / 32767) }')"
    fi
  done
}

for _ in $(seq 1 "$CONCURRENCY"); do worker & done
# '|| true': kill fails when the workers have already finished, which must not change the exit code
trap 'kill $(jobs -p) 2>/dev/null || true; rm -f "$RESULTS"' EXIT

printf '%-8s %-8s %-10s %-10s %-10s %-8s\n' TIME DESIRED INSERVICE CPU_AVG% REQUESTS ERRORS
while [[ $(date +%s) -lt $END ]]; do
  sleep 60
  read -r desired inservice < <(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --query "AutoScalingGroups[0].[DesiredCapacity, length(Instances[?LifecycleState=='InService'])]" --output text)
  (( inservice > MAX_SEEN )) && MAX_SEEN="$inservice"
  cpu="$(aws cloudwatch get-metric-statistics --namespace AWS/EC2 --metric-name CPUUtilization \
    --dimensions Name=AutoScalingGroupName,Value="$ASG" --statistics Average --period 60 \
    --start-time "$(date -u -d '-5 min' +%FT%TZ 2>/dev/null || date -u -v-5M +%FT%TZ)" --end-time "$(date -u +%FT%TZ)" \
    --query 'sort_by(Datapoints, &Timestamp)[-1].Average' --output text)"
  total="$(wc -l < "$RESULTS" | tr -d ' ')"
  errors="$(grep -cv '^200 ' "$RESULTS" || true)"
  printf '%-8s %-8s %-10s %-10s %-10s %-8s\n' "$(date +%H:%M)" "$desired" "$inservice" "${cpu%.*}" "$total" "$errors"
done

wait
total="$(wc -l < "$RESULTS" | tr -d ' ')"
errors="$(grep -cv '^200 ' "$RESULTS" || true)"
avg="$(awk '{s+=$2} END {if (NR) printf "%.2f", s/NR}' "$RESULTS")"
error_pct="$(awk -v e="$errors" -v t="$total" 'BEGIN { if (t) printf "%.1f", 100*e/t; else print 100 }')"
ok "Done: $total requests, $errors non-200 ($error_pct %), average response time ${avg}s, servers $START_SIZE -> max $MAX_SEEN"
CODES="$(awk '{print $1}' "$RESULTS" | sort | uniq -c | sort -rn | awk '{printf "%s:%s ", $2, $1}')"
info "Status codes (000 = no answer within 30 s): $CODES"
info "Scale-in happens automatically about 15 minutes after the load stops."

SCALED=false; [[ "$MAX_SEEN" -gt "$MIN_GROUP_SIZE" ]] && SCALED=true
LOW_ERRORS=false; awk -v p="$error_pct" 'BEGIN { exit !(p < 5) }' && LOW_ERRORS=true
mark() { if [[ "$1" == "true" ]]; then echo PASS; else echo '**FAIL**'; fi; }

if [[ "$THINK" == "0" ]]; then
  # Stress mode: the point is to prove that the group scales out
  [[ -n "${RESULT_FILE:-}" ]] && echo "| Scaling | Stress ($CONCURRENCY visitors without pause): Auto Scaling added servers | $(mark "$SCALED") | $START_SIZE -> max $MAX_SEEN servers; $error_pct % errors, avg ${avg}s, codes: $CODES |" >> "$RESULT_FILE"
  [[ "$SCALED" == "true" ]]
else
  # Month-end mode: the point is that real visitors are served
  [[ -n "${RESULT_FILE:-}" ]] && echo "| Scaling | Month-end peak ($CONCURRENCY visitors, think ${THINK}s): portal served them (< 5 % errors) | $(mark "$LOW_ERRORS") | $total requests, $error_pct % errors, avg ${avg}s; servers $START_SIZE -> max $MAX_SEEN |" >> "$RESULT_FILE"
  [[ "$LOW_ERRORS" == "true" ]]
fi
```

### *__V49_alarm-test.sh__*

```bash
#!/usr/bin/env bash
# Triggers the monitoring alarms on purpose so the e-mail flow can be verified and documented.
# Runs through Systems Manager Run Command - no SSH and no open ports needed.
#
# Usage:
#   scripts/V49_alarm-test.sh cpu [--wait]      # 12 min of 100 % CPU on one server   -> nordvik-web-cpu-high
#   scripts/V49_alarm-test.sh memory [--wait]   # holds memory at ~88 % for 12 min (swap off) -> nordvik-web-memory-high
#   scripts/V49_alarm-test.sh disk [--wait]     # fills the root disk to ~88 % for 15 min -> nordvik-web-disk-high
#   scripts/V49_alarm-test.sh all [--wait]      # all three at once
#   scripts/V49_alarm-test.sh status            # shows the state of all Nordvik alarms
#
# --wait   watches all alarms at once (max 20 min) and passes each one that went to ALARM, even if it
#          has already recovered (read from the alarm history). Exits non-zero if one never fired.
#          With RESULT_FILE set, one line per alarm is appended for the test report.
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

TEST="${1:-status}"
WAIT=false
[[ "${2:-}" == "--wait" ]] && WAIT=true

CPU_SCRIPT=$(cat <<'EOS'
setsid nohup timeout 720 sh -c 'for c in $(seq $(nproc)); do yes > /dev/null & done; wait' >/dev/null 2>&1 &
echo "CPU stress started for 12 minutes on $(hostname)"
EOS
)

# Holds memory at ~88 % used for 12 minutes, adaptively: it allocates 16 MB at a time until /proc/meminfo
# shows 88 % used and tops up if the kernel reclaims anything. It always keeps at least 80 MB available,
# so nothing is OOM-killed. Runs as its own systemd unit (not inside the SSM agent's control group) and
# with swap switched off for the duration - with swap the kernel moves other processes out and memory use
# levels off around 70 % (seen in testing). Progress is logged to /var/log/nordvik-mem-test.log.
MEMORY_SCRIPT=$(cat <<'EOS'
cat > /var/tmp/nordvik-mem-test.py <<'PY'
import time

def meminfo():
    info = {line.split(":")[0]: int(line.split()[1]) * 1024 for line in open("/proc/meminfo")}
    return info

def usage():
    info = meminfo()
    total = info["MemTotal"]
    by_available = (total - info["MemAvailable"]) / total
    # The CloudWatch agent (gopsutil) counts used = total - free - buffers - cached
    by_agent = (total - info["MemFree"] - info["Buffers"] - info["Cached"] - info.get("SReclaimable", 0)) / total
    return total, info["MemAvailable"], by_available, by_agent

TARGET, CHUNK, KEEP_FREE = 0.88, 16 * 1024 * 1024, 80 * 1024 * 1024
blocks, end, value, last_log = [], time.time() + 720, 0, 0
with open("/var/log/nordvik-mem-test.log", "a") as log:
    while time.time() < end:
        total, available, used_avail, used_agent = usage()
        used = max(used_avail, used_agent)
        if used < TARGET and available - CHUNK > KEEP_FREE:
            block = bytearray(CHUNK)
            for i in range(0, CHUNK, 4096):
                block[i] = 1
            blocks.append(block)
            continue
        value = (value + 1) % 256
        for block in blocks:
            for i in range(0, CHUNK, 4096):
                block[i] = value
        if time.time() - last_log > 30:
            log.write(f"{time.strftime('%H:%M:%S')} used(available) {used_avail:.1%} used(agent) {used_agent:.1%} "
                      f"available {available // 1048576} MB held {len(blocks) * 16} MB\n")
            log.flush()
            last_log = time.time()
        time.sleep(2)
PY
systemctl stop nordvik-memtest 2>/dev/null || true
systemd-run --unit=nordvik-memtest --collect sh -c 'swapoff -a; timeout 740 python3 /var/tmp/nordvik-mem-test.py; swapon -a'
echo "Memory stress started for 12 minutes on $(hostname) (own systemd unit, swap off) - progress in /var/log/nordvik-mem-test.log"
EOS
)

DISK_SCRIPT=$(cat <<'EOS'
FILL=/var/tmp/nordvik-alarm-test.fill
read -r SIZE USED < <(df --output=size,used -B1 / | tail -1)
NEED=$(( SIZE * 88 / 100 - USED ))
[ "$NEED" -gt 0 ] && fallocate -l "$NEED" "$FILL"
setsid nohup sh -c "sleep 900; rm -f $FILL" >/dev/null 2>&1 &
df -h /
echo "Disk filled to about 88 percent for 15 minutes on $(hostname)"
EOS
)

alarm_state() {
  aws cloudwatch describe-alarms --alarm-names "$1" --query 'MetricAlarms[0].StateValue' --output text
}

# went_to_alarm <alarm-name> <since ISO-8601> - prints the time of the first OK->ALARM change since then.
# Reads the alarm history, so an alarm that fired and has already recovered still counts.
went_to_alarm() {
  aws cloudwatch describe-alarm-history --alarm-name "$1" --history-item-type StateUpdate \
    --start-date "$2" --query "AlarmHistoryItems[?contains(HistorySummary, 'to ALARM')].Timestamp | [-1]" \
    --output text 2>/dev/null
}

# peak_value <alarm-name> - highest value the stressed server reported since the test started,
# so a failed alarm shows whether the stress never reached the threshold or the alarm missed it
peak_value() {
  local query
  case "$1" in
    *cpu-high)    query="SELECT MAX(CPUUtilization) FROM \"AWS/EC2\" WHERE InstanceId = '$INSTANCE'" ;;
    *memory-high) query="SELECT MIN(mem_available_percent) FROM CWAgent WHERE InstanceId = '$INSTANCE'" ;;
    *disk-high)   query="SELECT MAX(disk_used_percent) FROM CWAgent WHERE InstanceId = '$INSTANCE' AND path = '/'" ;;
    *) echo "n/a"; return ;;
  esac
  aws cloudwatch get-metric-data --start-time "$TEST_START" --end-time "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
    --metric-data-queries "[{\"Id\":\"p\",\"Expression\":\"${query//\"/\\\"}\",\"Period\":60}]" \
    --query "$( [[ "$1" == *memory-high ]] && echo 'min' || echo 'max' )(MetricDataResults[0].Values)" \
    --output text 2>/dev/null | awk '{ printf "%.1f", $1 }'
}

peak_label() { if [[ "$1" == *memory-high ]]; then echo "lowest memory available"; else echo "highest value"; fi; }

# wait_for_alarms <name...> - watches all alarms at the same time (max 20 min)
wait_for_alarms() {
  local name stamp elapsed reason peak pending=("$@") still
  local started; started=$(date +%s)
  while (( ${#pending[@]} > 0 )); do
    still=()
    elapsed=$(( $(date +%s) - started ))
    for name in "${pending[@]}"; do
      stamp="$(went_to_alarm "$name" "$TEST_START")"
      if [[ -n "$stamp" && "$stamp" != "None" ]]; then
        ok "$name went to ALARM at $stamp (about $((elapsed / 60)) min after start) - e-mail sent to the operations topic"
        [[ -n "${RESULT_FILE:-}" ]] && echo "| Alarm | $name | PASS | ALARM at $stamp, about $((elapsed / 60)) min after the stress started |" >> "$RESULT_FILE"
      elif (( elapsed > 1200 )); then
        reason="$(aws cloudwatch describe-alarms --alarm-names "$name" --query 'MetricAlarms[0].StateReason' --output text)"
        peak="$(peak_value "$name")"
        warn "$name did not go to ALARM from the stress within 20 minutes - $(peak_label "$name") on $INSTANCE: ${peak} % - $reason"
        NOT_FIRED+=("$name|$peak")
      else
        still+=("$name")
      fi
    done
    pending=("${still[@]+"${still[@]}"}")
    if (( ${#pending[@]} > 0 )); then sleep 30; fi
  done
  return 0   # never let the loop's last test leak out as a failure under set -e
}

case "$TEST" in
  status)
    aws cloudwatch describe-alarms --alarm-name-prefix "$PROJECT-" \
      --query 'MetricAlarms[].[AlarmName,StateValue,StateUpdatedTimestamp]' --output table
    exit 0
    ;;
  cpu)    SCRIPT="$CPU_SCRIPT";    ALARMS=("$PROJECT-web-cpu-high") ;;
  memory) SCRIPT="$MEMORY_SCRIPT"; ALARMS=("$PROJECT-web-memory-high") ;;
  disk)   SCRIPT="$DISK_SCRIPT";   ALARMS=("$PROJECT-web-disk-high") ;;
  all)    SCRIPT="$CPU_SCRIPT
$MEMORY_SCRIPT
$DISK_SCRIPT"
          ALARMS=("$PROJECT-web-cpu-high" "$PROJECT-web-memory-high" "$PROJECT-web-disk-high") ;;
  *) die "Usage: $0 cpu|memory|disk|all|status [--wait]" ;;
esac

INSTANCE="$(healthy_instance_ids | awk '{print $1}')"
[[ -n "$INSTANCE" && "$INSTANCE" != "None" ]] || die "No web server in service"

# Clean start: an earlier run may still be stressing a server and keeping its alarm in ALARM. Then no new
# OK -> ALARM change can happen and the test would wrongly report the alarm as not firing.
CLEANUP='pkill -x yes || true; pkill -f nordvik-alarm-test.fill || true; systemctl stop nordvik-memtest 2>/dev/null || true; swapon -a 2>/dev/null || true; rm -f /var/tmp/nordvik-alarm-test.fill; echo cleaned'
for id in $(web_instance_ids); do
  run_on_instance "$id" "$CLEANUP" >/dev/null 2>&1 || warn "Could not clean up $id"
done
info "Waiting until ${ALARMS[*]} are OK before stressing (max 10 min)"
NOT_OK=0
for _ in $(seq 1 20); do
  NOT_OK=0
  for alarm in "${ALARMS[@]}"; do [[ "$(alarm_state "$alarm")" == "OK" ]] || NOT_OK=$((NOT_OK + 1)); done
  if [[ "$NOT_OK" -eq 0 ]]; then break; fi
  sleep 30
done
if [[ "$NOT_OK" -eq 0 ]]; then ok "All alarms are OK - starting from a clean state"; else warn "$NOT_OK alarm(s) still not OK - results may be unreliable"; fi
TEST_START="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
info "Running $TEST test on $INSTANCE via Systems Manager Run Command"
run_on_instance "$INSTANCE" "$SCRIPT"
ok "Test started - alarms normally fire within 5-10 minutes"
[[ "$TEST" == "cpu" || "$TEST" == "all" ]] && warn "The CPU test may also make the Auto Scaling group add a server (expected behaviour)."

# verify_notification_chain <alarm-name> <peak> - when the stress could not push the metric over the
# threshold, prove the rest of the chain (alarm -> SNS -> e-mail) with set-alarm-state. CloudWatch runs the
# alarm actions exactly as for a real alarm and resets the state itself at the next evaluation.
verify_notification_chain() {
  local name="$1" peak="$2" since stamp
  since="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
  info "Verifying the notification chain of $name with set-alarm-state"
  aws cloudwatch set-alarm-state --alarm-name "$name" --state-value ALARM \
    --state-reason "Nordvik resilience test: notification chain check ($(peak_label "$name") ${peak} %)"
  for _ in $(seq 1 12); do
    stamp="$(went_to_alarm "$name" "$since")"
    if [[ -n "$stamp" && "$stamp" != "None" ]]; then
      ok "$name went to ALARM at $stamp via set-alarm-state - e-mail sent to the operations topic"
      [[ -n "${RESULT_FILE:-}" ]] && {
        echo "| Alarm | $name - metric under stress | INFO | $(peak_label "$name") during the stress: ${peak} % - the alarm did not fire from the synthetic load |" >> "$RESULT_FILE"
        echo "| Alarm | $name - notification chain (set-alarm-state) | PASS | ALARM at $stamp, actions ran (e-mail to the operations topic) |" >> "$RESULT_FILE"
      }
      return 0
    fi
    sleep 10
  done
  fail "$name: set-alarm-state did not reach ALARM"
  [[ -n "${RESULT_FILE:-}" ]] && echo "| Alarm | $name | **FAIL** | no ALARM from the stress ($(peak_label "$name") ${peak} %) and set-alarm-state did not work |" >> "$RESULT_FILE"
  return 1
}

if [[ "$WAIT" == "true" ]]; then
  FAILED=0
  NOT_FIRED=()
  wait_for_alarms "${ALARMS[@]}"
  for entry in "${NOT_FIRED[@]+"${NOT_FIRED[@]}"}"; do
    verify_notification_chain "${entry%%|*}" "${entry#*|}" || FAILED=$((FAILED + 1))
  done
  if [[ "$TEST" == "memory" || "$TEST" == "all" ]]; then
    info "Memory test log from $INSTANCE:"
    MEMLOG="$(run_on_instance "$INSTANCE" "tail -n 4 /var/log/nordvik-mem-test.log; grep -E 'MemTotal|MemAvailable|^Cached|SwapTotal' /proc/meminfo" || true)"
    echo "$MEMLOG"
    # '|| true': a missing log is information only and must never fail the test under set -e/pipefail
    LAST="$(grep 'used(available)' <<<"$MEMLOG" | tail -1 | tr -s ' \t' ' ' || true)"
    [[ -n "${RESULT_FILE:-}" && -n "$LAST" ]] && echo "| Alarm | memory stress on the server (own measurement) | INFO | ${LAST} |" >> "$RESULT_FILE"
  fi
  exit "$FAILED"
fi
info "Watch with: $0 status"
```

### *__V49_self-healing-test.sh__*

```bash
#!/usr/bin/env bash
# Self-healing test - shows that the environment repairs itself without anyone doing anything.
#
#   1. Process crash: kills Apache on one server (SIGKILL to the whole service).
#      systemd (Restart=always) must start it again within seconds - the server stays healthy.
#   2. Failing server: disables the health endpoint on one server while it keeps running.
#      The ALB must mark it unhealthy and stop sending it traffic, and Auto Scaling (HealthCheckType ELB)
#      must terminate it and launch a healthy replacement - while the portal keeps answering.
#
# Usage: scripts/V49_self-healing-test.sh
#
# PASS: Apache restarted, the server was taken out of service within 2 min, it was replaced within
# 15 min, and the portal answered at least 95 % of the probes meanwhile.
# With RESULT_FILE set, the result lines are appended for the test report.
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

ASG="$PROJECT-web-asg"
URL="$(stack_output app PortalUrl)/"
TG_ARN="$(aws elbv2 describe-target-groups --names "$PROJECT-web-tg" --query 'TargetGroups[0].TargetGroupArn' --output text)"
PROBES="$(mktemp)"
FAILED=0
mark() { if [[ "$1" == "true" ]]; then echo PASS; else echo '**FAIL**'; fi; }
report() { [[ -n "${RESULT_FILE:-}" ]] && echo "| Self-healing | $1 | $(mark "$2") | $3 |" >> "$RESULT_FILE"; return 0; }

target_state() {
  aws elbv2 describe-target-health --target-group-arn "$TG_ARN" --targets "Id=$1" \
    --query 'TargetHealthDescriptions[0].TargetHealth.State' --output text 2>/dev/null || echo "gone"
}
healthy_count() {
  aws elbv2 describe-target-health --target-group-arn "$TG_ARN" \
    --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text
}
in_service_ids() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'].InstanceId" --output text
}

# The oldest server is past the 10-minute health check grace period, so Auto Scaling acts on its health
# shellcheck disable=SC2046
VICTIM="$(aws ec2 describe-instances --instance-ids $(healthy_instance_ids) \
  --query 'sort_by(Reservations[].Instances[], &LaunchTime)[0].InstanceId' --output text)"
MIN_GROUP_SIZE="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query 'AutoScalingGroups[0].MinSize' --output text)"
info "Test server: $VICTIM (oldest in the group)   healthy targets now: $(healthy_count)"

# ---------------------------------------------------------------------------- 1. process crash
echo; info "1/2 Killing Apache on $VICTIM - systemd should restart it"
CRASH_OUT="$(run_on_instance "$VICTIM" "BEFORE=\$(systemctl show -p NRestarts --value httpd); systemctl kill -s SIGKILL httpd; for i in \$(seq 1 30); do sleep 1; if systemctl is-active --quiet httpd && [ \"\$(systemctl show -p NRestarts --value httpd)\" -gt \"\$BEFORE\" ]; then echo \"RESTARTED_AFTER=\$i\"; break; fi; done; systemctl is-active httpd" || true)"
echo "$CRASH_OUT"
RESTART_S="$(grep -o 'RESTARTED_AFTER=[0-9]*' <<<"$CRASH_OUT" | cut -d= -f2 || true)"
sleep 20
STATE_AFTER_CRASH="$(target_state "$VICTIM")"
if [[ -n "$RESTART_S" && "$STATE_AFTER_CRASH" == "healthy" ]]; then
  ok "Apache restarted after ${RESTART_S} s and the server stayed healthy"
  report "Crashed Apache restarted automatically (systemd)" true "back after ${RESTART_S} s, target still $STATE_AFTER_CRASH"
else
  fail "Apache was not restarted as expected (restart: ${RESTART_S:-none}, target: $STATE_AFTER_CRASH)"
  report "Crashed Apache restarted automatically (systemd)" false "restart: ${RESTART_S:-none}, target: $STATE_AFTER_CRASH"
  FAILED=$((FAILED + 1))
fi

# ---------------------------------------------------------------------------- 2. failing server
echo; info "2/2 Disabling the health check on $VICTIM - the ALB and Auto Scaling should replace it"
BEFORE_IDS="$(in_service_ids)"
probe() {
  while true; do
    printf '%s %s\n' "$(date +%T)" "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$URL")" >> "$PROBES"
    sleep 2
  done
}
probe & PROBE_PID=$!
restore() {
  kill "$PROBE_PID" 2>/dev/null || true
  # If the test stops early and the server still exists, give it its health endpoint back
  if [[ "$(target_state "$VICTIM")" =~ ^(healthy|unhealthy|initial)$ ]]; then
    run_on_instance "$VICTIM" "[ -f /var/www/html/healthz.php.disabled ] && mv /var/www/html/healthz.php.disabled /var/www/html/healthz.php; true" >/dev/null 2>&1 || true
  fi
  rm -f "$PROBES"
}
trap restore EXIT

T0=$(date +%s)
run_on_instance "$VICTIM" "mv /var/www/html/healthz.php /var/www/html/healthz.php.disabled && echo health-check-disabled"

UNHEALTHY_S=""
for _ in $(seq 1 36); do                       # max 3 min
  sleep 5
  state="$(target_state "$VICTIM")"
  if [[ "$state" == "unhealthy" || "$state" == "draining" || "$state" == "unused" || "$state" == "gone" ]]; then
    UNHEALTHY_S=$(( $(date +%s) - T0 )); break
  fi
done
info "ALB marked $VICTIM unhealthy after ${UNHEALTHY_S:-?} s"

REPLACED_S=""; NEW_ID=""
for _ in $(seq 1 90); do                       # max 15 min
  sleep 10
  current="$(in_service_ids)"
  victim_left=true; grep -qw "$VICTIM" <<<"$current" && victim_left=false
  NEW_ID="$(comm -13 <(tr '\t' '\n' <<<"$BEFORE_IDS" | sort) <(tr '\t' '\n' <<<"$current" | sort) | head -1)"
  if [[ "$victim_left" == "true" && -n "$NEW_ID" && "$(target_state "$NEW_ID")" == "healthy" && "$(healthy_count)" -ge "$MIN_GROUP_SIZE" ]]; then
    REPLACED_S=$(( $(date +%s) - T0 )); break
  fi
  info "waiting: $VICTIM in group: $([[ $victim_left == true ]] && echo no || echo yes)   new server: ${NEW_ID:-none}   healthy: $(healthy_count)"
done
sleep 10
kill "$PROBE_PID" 2>/dev/null || true

total="$(wc -l < "$PROBES" | tr -d ' ')"
good="$(grep -c ' 200$' "$PROBES" || true)"
availability="$(awk -v g="$good" -v t="$total" 'BEGIN { if (t) printf "%.2f", 100*g/t; else print 0 }')"

DETECTED=false; [[ -n "$UNHEALTHY_S" && "$UNHEALTHY_S" -le 120 ]] && DETECTED=true
REPLACED=false; [[ -n "$REPLACED_S" ]] && REPLACED=true
AVAILABLE=false; awk -v a="$availability" 'BEGIN { exit !(a >= 95) }' && AVAILABLE=true

report "ALB took the failing server out of service (<= 2 min)" "$DETECTED" "$VICTIM unhealthy after ${UNHEALTHY_S:-n/a} s"
report "Auto Scaling replaced the failing server (<= 15 min)" "$REPLACED" "replacement ${NEW_ID:-none} healthy after $(( ${REPLACED_S:-0} / 60 )) min $(( ${REPLACED_S:-0} % 60 )) s"
report "Portal answered during the failure (>= 95 %)" "$AVAILABLE" "$availability % of $total probes"

for result in "$DETECTED" "$REPLACED" "$AVAILABLE"; do [[ "$result" == "true" ]] || FAILED=$((FAILED + 1)); done
ok "Unhealthy after ${UNHEALTHY_S:-n/a} s, replaced after ${REPLACED_S:-n/a} s, availability $availability %"
exit "$FAILED"
```

### *__V49_az-failure-test.sh__*

```bash
#!/usr/bin/env bash
# Simulates the loss of a whole Availability Zone and measures portal availability meanwhile.
#
#   1. Removes one AZ's subnet from the Auto Scaling group -> its servers are replaced in the other AZ
#   2. Optionally forces an RDS Multi-AZ failover at the same time (--with-db-failover)
#   3. Probes the portal every 2 seconds and reports availability
#   4. Restores the original subnets and waits until servers run in both AZs again
#
# Usage: scripts/V49_az-failure-test.sh [--with-db-failover]
#
# PASS when availability stays at or above 95 % (90 % with a database failover, which takes 1-2 minutes).
# With RESULT_FILE set, the result lines are appended for the test report.
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

ASG="$PROJECT-web-asg"
URL="$(stack_output app PortalUrl)/"
PROBES="$(mktemp)"
WITH_DB=false
[[ "${1:-}" == "--with-db-failover" ]] && WITH_DB=true
THRESHOLD=95; [[ "$WITH_DB" == "true" ]] && THRESHOLD=90

ORIGINAL_SUBNETS="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query 'AutoScalingGroups[0].VPCZoneIdentifier' --output text)"
FAILED_SUBNET="${ORIGINAL_SUBNETS%%,*}"
REMAINING_SUBNET="${ORIGINAL_SUBNETS#*,}"
FAILED_AZ="$(aws ec2 describe-subnets --subnet-ids "$FAILED_SUBNET" --query 'Subnets[0].AvailabilityZone' --output text)"
RESTORED=false

restore() {
  if [[ "$RESTORED" != "true" ]]; then
    info "Restoring subnets: $ORIGINAL_SUBNETS"
    aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --vpc-zone-identifier "$ORIGINAL_SUBNETS"
    RESTORED=true
  fi
  kill "$PROBE_PID" 2>/dev/null || true
}

probe() {
  while true; do
    printf '%s %s\n' "$(date +%T)" "$(curl -s -o /dev/null -w '%{http_code}' --max-time 5 "$URL")" >> "$PROBES"
    sleep 2
  done
}

azs_in_service() {
  aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --query "AutoScalingGroups[0].Instances[?LifecycleState=='InService'].AvailabilityZone" --output text \
    | tr '\t' '\n' | sort -u | wc -l | tr -d ' '
}

DB_AZ_BEFORE="$(aws rds describe-db-instances --db-instance-identifier "$PROJECT-db" \
  --query 'DBInstances[0].AvailabilityZone' --output text)"

info "Simulating loss of $FAILED_AZ (subnet $FAILED_SUBNET) - probing $URL"
probe & PROBE_PID=$!
trap restore EXIT
sleep 10

aws autoscaling update-auto-scaling-group --auto-scaling-group-name "$ASG" --vpc-zone-identifier "$REMAINING_SUBNET"
ok "Auto Scaling group now only uses the remaining AZ"

if [[ "$WITH_DB" == "true" ]]; then
  info "Forcing RDS Multi-AZ failover (database currently in $DB_AZ_BEFORE)"
  aws rds reboot-db-instance --db-instance-identifier "$PROJECT-db" --force-failover >/dev/null
fi

info "Waiting until no server is left in $FAILED_AZ (normally 5-10 minutes)"
for _ in $(seq 1 60); do
  sleep 20
  left="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --query "length(AutoScalingGroups[0].Instances[?AvailabilityZone=='$FAILED_AZ'])" --output text)"
  inservice="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
    --query "length(AutoScalingGroups[0].Instances[?LifecycleState=='InService'])" --output text)"
  info "servers left in $FAILED_AZ: $left   in service: $inservice   last probe: $(tail -1 "$PROBES")"
  [[ "$left" == "0" ]] && break
done

DB_AZ_AFTER="$DB_AZ_BEFORE"
if [[ "$WITH_DB" == "true" ]]; then
  # The failover can start several minutes after the API call - wait until the primary has moved
  info "Waiting for the database to move away from $DB_AZ_BEFORE (max 15 min)"
  for _ in $(seq 1 90); do
    DB_AZ_AFTER="$(aws rds describe-db-instances --db-instance-identifier "$PROJECT-db" \
      --query 'DBInstances[0].AvailabilityZone' --output text)"
    [[ "$DB_AZ_AFTER" != "$DB_AZ_BEFORE" ]] && break
    sleep 10
  done
  aws rds wait db-instance-available --db-instance-identifier "$PROJECT-db"
  info "Database primary: $DB_AZ_BEFORE -> $DB_AZ_AFTER"
  aws rds describe-events --source-type db-instance --source-identifier "$PROJECT-db" --duration 30 \
    --query "Events[?contains(Message, 'ailover')].[Date, Message]" --output text || true
fi
sleep 30
kill "$PROBE_PID" 2>/dev/null || true

total="$(wc -l < "$PROBES" | tr -d ' ')"
good="$(grep -c ' 200$' "$PROBES" || true)"
availability="$(awk -v g="$good" -v t="$total" 'BEGIN { if (t) printf "%.2f", 100*g/t; else print 0 }')"
ok "Probes: $total   HTTP 200: $good   availability during the AZ loss: $availability %"
grep -v ' 200$' "$PROBES" | head -20 || true

restore
healthy_targets() {
  local tg
  tg="$(aws elbv2 describe-target-groups --names "$PROJECT-web-tg" --query 'TargetGroups[0].TargetGroupArn' --output text)"
  aws elbv2 describe-target-health --target-group-arn "$tg" \
    --query "length(TargetHealthDescriptions[?TargetHealth.State=='healthy'])" --output text
}
MIN_GROUP_SIZE="$(aws autoscaling describe-auto-scaling-groups --auto-scaling-group-names "$ASG" \
  --query "AutoScalingGroups[0].MinSize" --output text)"
info "Waiting until servers run in both AZs and pass the load balancer health check (max 25 min)"
for _ in $(seq 1 50); do
  [[ "$(azs_in_service)" -ge 2 && "$(healthy_targets)" -ge "$MIN_GROUP_SIZE" ]] && break
  sleep 30
done
BOTH_AZS=false; [[ "$(azs_in_service)" -ge 2 && "$(healthy_targets)" -ge "$MIN_GROUP_SIZE" ]] && BOTH_AZS=true
ok "After restore: servers in $(azs_in_service) AZ(s), $(healthy_targets) healthy behind the ALB"

PASSED=false; awk -v a="$availability" -v t="$THRESHOLD" 'BEGIN { exit !(a >= t) }' && PASSED=true

if [[ -n "${RESULT_FILE:-}" ]]; then
  echo "| Availability | Portal answered while $FAILED_AZ was lost (>= $THRESHOLD %) | $([[ $PASSED == true ]] && echo PASS || echo '**FAIL**') | $availability % of $total probes |" >> "$RESULT_FILE"
  if [[ "$WITH_DB" == "true" ]]; then
    DB_OK=false; [[ "$DB_AZ_AFTER" != "$DB_AZ_BEFORE" ]] && DB_OK=true
    echo "| Availability | Database failed over to the standby AZ | $([[ $DB_OK == true ]] && echo PASS || echo '**FAIL**') | $DB_AZ_BEFORE -> $DB_AZ_AFTER |" >> "$RESULT_FILE"
  fi
  echo "| Availability | Servers back in both AZs and healthy after the test | $([[ $BOTH_AZS == true ]] && echo PASS || echo '**FAIL**') | $(azs_in_service) AZs, $(healthy_targets) healthy targets |" >> "$RESULT_FILE"
fi
[[ "$PASSED" == "true" ]]
```

### *__V49_backup-now.sh__*

```bash
#!/usr/bin/env bash
# Runs the backup immediately on one web server, checks the result in S3 and refreshes the
# backup freshness metric. Verifies the backup chain without waiting for the night run.
#
# Usage: scripts/V49_backup-now.sh
#
# PASS when a new, non-empty database dump and the file-sync marker reached S3 in the last 15 minutes.
# With RESULT_FILE set, the result line is appended for the test report.
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

INSTANCE="$(healthy_instance_ids | awk '{print $1}')"
BUCKET="$(stack_output data BackupBucketName)"

info "Running backup on $INSTANCE"
run_on_instance "$INSTANCE" "FORCE=1 /usr/local/bin/nordvik-backup.sh; tail -n 5 /var/log/nordvik-backup.log" || true

# Newest object under a prefix: "key<TAB>size<TAB>last-modified"
newest() {
  aws s3api list-objects-v2 --bucket "$BUCKET" --prefix "$1" \
    --query 'sort_by(Contents, &LastModified)[-1].[Key, Size, LastModified]' --output text 2>/dev/null || true
}
age_minutes() {
  local stamp
  stamp="$(date -u -d "$1" +%s 2>/dev/null || echo 0)"
  echo $(( ( $(date -u +%s) - stamp ) / 60 ))
}

read -r DB_KEY DB_SIZE DB_TIME <<<"$(newest db/)"
read -r _ _ FILES_TIME <<<"$(newest files/last-backup.json)"
DB_AGE="$(age_minutes "${DB_TIME:-1970-01-01}")"
FILES_AGE="$(age_minutes "${FILES_TIME:-1970-01-01}")"

info "Newest database dump: ${DB_KEY:-none} (${DB_SIZE:-0} bytes, $DB_AGE min old)"
info "File sync marker:     files/last-backup.json ($FILES_AGE min old)"

info "Refreshing the backup freshness metric"
OUT="$(mktemp)"
aws lambda invoke --function-name "$PROJECT-backup-check" "$OUT" >/dev/null && cat "$OUT" && echo
rm -f "$OUT"

PASSED=false
[[ "$DB_AGE" -le 15 && "${DB_SIZE:-0}" -gt 0 && "$FILES_AGE" -le 15 ]] && PASSED=true
if [[ -n "${RESULT_FILE:-}" ]]; then
  echo "| Backup | Database dump and file sync reached S3 | $([[ $PASSED == true ]] && echo PASS || echo '**FAIL**') | dump ${DB_SIZE:-0} bytes, $DB_AGE min old; files $FILES_AGE min old |" >> "$RESULT_FILE"
fi
if [[ "$PASSED" == "true" ]]; then
  ok "Backup chain verified"
else
  fail "No fresh backup found in s3://$BUCKET"
  exit 1
fi
```

### *__V49_create-iam-users.sh__*

```bash
#!/usr/bin/env bash
# Creates the people who use the environment and places them in the right group.
# Users get no permissions of their own - the group only allows assuming the matching role
# (nordvik-it-ops-admin or nordvik-consultant-readonly), which requires MFA.
#
# Usage:
#   scripts/V49_create-iam-users.sh it-ops anna.lind erik.berg sara.nyberg
#   scripts/V49_create-iam-users.sh consultant consultant.extern
#
# Each user gets a one-time console password that must be changed at first sign-in.
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

[[ $# -ge 2 ]] || die "Usage: $0 <it-ops|consultant> <username> [username...]"
case "$1" in
  it-ops)     GROUP="$PROJECT-it-ops" ;;
  consultant) GROUP="$PROJECT-consultants" ;;
  *) die "Group must be it-ops or consultant" ;;
esac
shift

ACCOUNT_ID="$(aws sts get-caller-identity --query Account --output text)"

# Account-wide password policy (applies to all IAM users in the account)
aws iam update-account-password-policy \
  --minimum-password-length 14 --require-symbols --require-numbers \
  --require-uppercase-characters --require-lowercase-characters \
  --allow-users-to-change-password --password-reuse-prevention 5 --max-password-age 90
ok "Account password policy set (14+ characters, 90 days)"

for user in "$@"; do
  if aws iam get-user --user-name "$user" >/dev/null 2>&1; then
    warn "$user already exists - only adding to $GROUP"
  else
    aws iam create-user --user-name "$user" --path "/$PROJECT/" \
      --tags Key=Project,Value="$PROJECT" Key=Group,Value="$GROUP" >/dev/null
    password="$(openssl rand -hex 8)Aa1!"
    aws iam create-login-profile --user-name "$user" --password "$password" --password-reset-required >/dev/null
    ok "Created $user - one-time password: $password"
  fi
  aws iam add-user-to-group --user-name "$user" --group-name "$GROUP"
  ok "$user is a member of $GROUP"
done

echo
info "Console sign-in:  https://$ACCOUNT_ID.signin.aws.amazon.com/console"
info "Each user must: 1) change password  2) add an MFA device (IAM > Security credentials)"
info "Then switch role: $(stack_output iam "$([[ $GROUP == *it-ops ]] && echo ItOpsSwitchRoleUrl || echo ConsultantSwitchRoleUrl)")"
```

### *__V49_set-admin-cidr.sh__*

```bash
#!/usr/bin/env bash
# Changes the administrative network everywhere it is enforced:
#   - ALB listener rules for /wp-admin and /wp-login.php   (stack app)
#   - IAM trust policy of the IT operations role           (stack iam)
#   - IAM deny of Session Manager / Run Command outside it  (stack iam)
#
# Lab:        scripts/V49_set-admin-cidr.sh                    (your current public IP/32)
# Handover:   scripts/V49_set-admin-cidr.sh 198.51.100.0/24    (Nordvik office network)
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

if [[ $# -ge 1 ]]; then
  ADMIN_CIDR="$1"
else
  ADMIN_CIDR="$(detect_admin_cidr)" || die "Could not detect your public IP - pass a CIDR as argument"
fi
[[ "$ADMIN_CIDR" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}/([0-9]|[12][0-9]|3[0-2])$ ]] || die "Not a valid IPv4 CIDR: $ADMIN_CIDR"

info "Setting the administrative network to $ADMIN_CIDR"
export ADMIN_CIDR
bash "$(dirname "$0")/V49_deploy.sh" iam app

# Keep the config file in sync so the next full deploy does not revert the change
if [[ -f "$CONFIG_FILE" ]]; then
  if grep -q '^ADMIN_CIDR=' "$CONFIG_FILE"; then
    sed -i.bak "s|^ADMIN_CIDR=.*|ADMIN_CIDR=$ADMIN_CIDR|" "$CONFIG_FILE" && rm -f "$CONFIG_FILE.bak"
  else
    echo "ADMIN_CIDR=$ADMIN_CIDR" >> "$CONFIG_FILE"
  fi
  ok "Updated ADMIN_CIDR in ${CONFIG_FILE#"$ROOT_DIR"/}"
fi
```

### *__V49_destroy.sh__*

```bash
#!/usr/bin/env bash
# Removes the whole Nordvik environment (reverse dependency order) to stop all costs.
# The RDS instance leaves a final snapshot (DeletionPolicy: Snapshot) - delete it manually if not needed.
# The backup bucket is retained by CloudFormation and is emptied and deleted here.
#
# Usage: scripts/V49_destroy.sh [--yes] [--keep-github] [--delete-snapshots]
#   --yes               no interactive confirmation (used by GitHub Actions)
#   --keep-github       keep stack 07 (the GitHub deploy role) - required when run from GitHub Actions,
#                       since a role cannot delete itself while it is being used
#   --delete-snapshots  also delete the final RDS snapshot(s) (otherwise they are kept and cost storage)
set -euo pipefail
source "$(dirname "$0")/V49_lib.sh"
require_cli

ASSUME_YES=false; KEEP_GITHUB=false; DELETE_SNAPSHOTS=false
for arg in "$@"; do
  case "$arg" in
    --yes) ASSUME_YES=true ;;
    --keep-github) KEEP_GITHUB=true ;;
    --delete-snapshots) DELETE_SNAPSHOTS=true ;;
    *) die "Unknown option: $arg" ;;
  esac
done

if [[ "$ASSUME_YES" != "true" ]]; then
  warn "This deletes ALL Nordvik stacks in $AWS_REGION and the budget in $BUDGET_REGION, including the backup bucket."
  read -r -p "Type the project name ($PROJECT) to continue: " answer
  [[ "$answer" == "$PROJECT" ]] || die "Aborted"
fi

# Deletes every object version and delete marker in a versioned bucket, then the bucket itself
empty_and_delete_bucket() {
  local bucket="$1" kind batch
  aws s3api head-bucket --bucket "$bucket" 2>/dev/null || return 0
  info "Emptying bucket $bucket"
  for kind in Versions DeleteMarkers; do
    while true; do
      batch="$(aws s3api list-object-versions --bucket "$bucket" --no-paginate \
        --query "{Objects: ${kind}[:1000].{Key: Key, VersionId: VersionId}, Quiet: \`true\`}" --output json)"
      grep -q '"Key"' <<<"$batch" || break
      aws s3api delete-objects --bucket "$bucket" --delete "$batch" >/dev/null
    done
  done
  aws s3api delete-bucket --bucket "$bucket"
  ok "Deleted bucket $bucket"
}

# IAM groups cannot be deleted while they have members. The users themselves are kept
# (they were created by V49_create-iam-users.sh, not by CloudFormation).
empty_iam_groups() {
  local group user
  for group in "$PROJECT-it-ops" "$PROJECT-consultants"; do
    aws iam get-group --group-name "$group" >/dev/null 2>&1 || continue
    for user in $(aws iam get-group --group-name "$group" --query 'Users[].UserName' --output text); do
      aws iam remove-user-from-group --group-name "$group" --user-name "$user"
      info "Removed $user from $group (the user still exists)"
    done
  done
}

delete_stack() {
  local name region
  name="$(stack_name "$1")"
  region="$(region_for "$1")"
  aws cloudformation describe-stacks --region "$region" --stack-name "$name" >/dev/null 2>&1 || { info "$name does not exist"; return 0; }
  info "Deleting $name ($region)"
  aws cloudformation delete-stack --region "$region" --stack-name "$name"
  aws cloudformation wait stack-delete-complete --region "$region" --stack-name "$name"
  ok "$name deleted"
}

BACKUP_BUCKET="$(stack_output data BackupBucketName || true)"
TRAIL_BUCKET="$(stack_output foundation TrailBucketName || true)"

if [[ "$KEEP_GITHUB" == "true" ]]; then
  info "Keeping $(stack_name github) (GitHub deploy role)"
else
  delete_stack github
fi
delete_stack monitoring
delete_stack app
empty_iam_groups
delete_stack iam
delete_stack data
delete_stack security
delete_stack network

# Both buckets are retained by CloudFormation; remove them once the trail has stopped writing
delete_stack foundation
delete_stack budget
[[ -n "$TRAIL_BUCKET" && "$TRAIL_BUCKET" != "None" ]] && empty_and_delete_bucket "$TRAIL_BUCKET" || true
[[ -n "$BACKUP_BUCKET" && "$BACKUP_BUCKET" != "None" ]] && empty_and_delete_bucket "$BACKUP_BUCKET" || true

SNAPSHOTS="$(aws rds describe-db-snapshots --snapshot-type manual \
  --query "DBSnapshots[?starts_with(DBSnapshotIdentifier, '$PROJECT')].DBSnapshotIdentifier" --output text || true)"
if [[ -n "$SNAPSHOTS" && "$SNAPSHOTS" != "None" ]]; then
  if [[ "$DELETE_SNAPSHOTS" == "true" ]]; then
    for snapshot in $SNAPSHOTS; do
      aws rds delete-db-snapshot --db-snapshot-identifier "$snapshot" >/dev/null
      ok "Deleted RDS snapshot $snapshot"
    done
  else
    info "Final RDS snapshot(s) kept - delete when no longer needed (or rerun with --delete-snapshots):"
    printf '  %s\n' $SNAPSHOTS
  fi
fi
ok "Environment removed"
```

### *__nordvik.env.example__*

```bash
# Nordvik tenant portal - deployment settings.
# Copy to config/nordvik.env (ignored by git) and adjust:  cp config/nordvik.env.example config/nordvik.env

AWS_REGION=eu-north-1               # Stockholm - all data stays in Sweden
PROJECT=nordvik                     # company prefix for every resource name
BUCKET_SUFFIX=03timnor-01           # username + sequence number -> nordvik-backup-03timnor-01

ALERT_EMAIL=you@example.com         # lab: your own e-mail. Production: Nordvik operations mail

# Administrative network. Empty = your current public IP/32 is detected automatically (lab).
# Production (at handover):  ADMIN_CIDR=198.51.100.0/24
ADMIN_CIDR=

MONTHLY_BUDGET_USD=120
ENABLE_CLOUDTRAIL=true              # false if the account already has a trail

# Compute
INSTANCE_TYPE=t3.micro
MIN_SIZE=2                          # one server per Availability Zone
MAX_SIZE=6
MONTH_END_MIN_SIZE=4                # 25th - 2nd
WORDPRESS_VERSION=latest

# Cost / availability switches
DB_MULTI_AZ=true                    # false = cheaper lab mode inside the free tier (no AZ failover for the DB)
DB_INSTANCE_CLASS=db.t4g.micro
DB_BACKUP_RETENTION_DAYS=1          # max 1 on AWS Free plan accounts (S3 dumps give the 30 days)
NAT_TYPE=Instance                   # Instance (about 6 USD/month) or Gateway (about 35 USD/month)
NAT_INSTANCE_TYPE=t4g.micro         # must be Free Tier eligible on AWS Free plan accounts
ENABLE_WAF=false                    # true = AWS WAF managed rules (about 8-10 USD/month)
REQUIRE_MFA=true                    # MFA required to assume the IT operations / consultant roles

# Optional HTTPS (requires your own domain and an ACM certificate in eu-north-1)
CERTIFICATE_ARN=
DOMAIN_NAME=

# Optional cross-account consultant
CONSULTANT_ACCOUNT_ID=
CONSULTANT_EXTERNAL_ID=              # random value agreed with the consultant (openssl rand -hex 16)

# Optional GitHub Actions deployment (stack 07)
GITHUB_OWNER=03timnor
GITHUB_REPO=AWS_MOV25
GITHUB_OWNER_ID=318544287           # numeric IDs GitHub puts in the OIDC token (public, not secret)
GITHUB_REPO_ID=1418507376
CREATE_OIDC_PROVIDER=true
```

### *__.github/workflows/V49_validate.yml__*

```yaml
# V49 Examination - lints the CloudFormation templates and shell scripts in V49_Examination/.
# Only runs when something in V49_Examination (or this workflow) changes, so other weeks are unaffected.
# No AWS credentials needed.
name: V49 validate

on:
  push:
    paths:
      - "V49_Examination/**"
      - ".github/workflows/V49_*.yml"
  pull_request:
    paths:
      - "V49_Examination/**"
      - ".github/workflows/V49_*.yml"
  workflow_dispatch:

permissions:
  contents: read

defaults:
  run:
    working-directory: V49_Examination

jobs:
  lint:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v5

      - uses: actions/setup-python@v6
        with:
          python-version: "3.12"

      - name: Install linters
        run: |
          pip install cfn-lint
          sudo apt-get update && sudo apt-get install -y shellcheck

      - name: Lint CloudFormation and scripts
        run: bash scripts/V49_validate.sh --offline
```

### *__.github/workflows/V49_deploy.yml__*

```yaml
# V49 Examination - deploys the Nordvik environment from V49_Examination/ with short-lived
# credentials (OpenID Connect). No AWS access keys are stored in GitHub.
#
# Prerequisites (once):
#   1. Locally: V49_Examination/scripts/V49_deploy.sh github   -> creates nordvik-github-deploy-role
#   2. GitHub > Settings > Environments > "production" (add yourself as required reviewer)
#   3. GitHub > Settings > Secrets and variables > Actions > Variables:
#        AWS_DEPLOY_ROLE_ARN, ALERT_EMAIL, ADMIN_CIDR (198.51.100.0/24 in production)
#        ENABLE_WEEKLY_REFRESH = true   (optional - turns on the Monday image refresh)
#        DB_MULTI_AZ = false            (optional - default true; set false only if the account does not allow Multi-AZ)
#        DB_BACKUP_RETENTION_DAYS = 7   (optional - default 1, the Free plan maximum)
#
# The weekly run redeploys the app stack only. The AMI is resolved on every deploy, so new servers
# start from the latest patched Amazon Linux image (rolling replacement, portal stays up).
name: V49 deploy

on:
  workflow_dispatch:
    inputs:
      stacks:
        description: "Stacks to deploy (space separated, empty = all)"
        required: false
        default: ""
  schedule:
    - cron: "0 4 * * 1"   # Mondays 04:00 UTC

permissions:
  id-token: write
  contents: read

concurrency:
  group: v49-nordvik-deploy
  cancel-in-progress: false

defaults:
  run:
    working-directory: V49_Examination

jobs:
  deploy:
    # The scheduled run only happens when explicitly enabled (avoids failing runs after the course)
    if: github.event_name != 'schedule' || vars.ENABLE_WEEKLY_REFRESH == 'true'
    runs-on: ubuntu-latest
    environment: production
    env:
      AWS_REGION: eu-north-1
      ALERT_EMAIL: ${{ vars.ALERT_EMAIL }}
      ADMIN_CIDR: ${{ vars.ADMIN_CIDR }}
      DB_MULTI_AZ: ${{ vars.DB_MULTI_AZ || 'true' }}
      DB_BACKUP_RETENTION_DAYS: ${{ vars.DB_BACKUP_RETENTION_DAYS || '1' }}
      CONFIG_FILE: /dev/null
    steps:
      - uses: actions/checkout@v5

      - uses: actions/setup-python@v6
        with:
          python-version: "3.12"

      - name: Validate templates and scripts
        run: |
          pip install cfn-lint
          bash scripts/V49_validate.sh --offline

      - name: AWS credentials via OIDC (no stored keys)
        uses: aws-actions/configure-aws-credentials@v5
        with:
          role-to-assume: ${{ vars.AWS_DEPLOY_ROLE_ARN }}
          aws-region: eu-north-1
          role-duration-seconds: 7200
          mask-aws-account-id: true
          role-session-name: github-v49-${{ github.run_id }}

      - name: Deploy
        env:
          STACKS: ${{ github.event.inputs.stacks }}
          EVENT: ${{ github.event_name }}
        run: |
          test -n "$ADMIN_CIDR" || { echo "Set the ADMIN_CIDR repository variable"; exit 1; }
          if [ "$EVENT" = "schedule" ]; then
            bash scripts/V49_deploy.sh app
          else
            # shellcheck disable=SC2086 - word splitting of the stack list is intended
            bash scripts/V49_deploy.sh $STACKS
          fi

      - name: Verify
        run: bash scripts/V49_verify.sh --skip-instance-tests

      - name: Upload verification report
        if: always()
        uses: actions/upload-artifact@v5
        with:
          name: v49-verification-report
          path: V49_Examination/docs/verification-*.md
          if-no-files-found: ignore
```

### *__.github/workflows/V49_verify.yml__*

```yaml
# V49 Examination - verifies that the running Nordvik environment meets the requirements
# (network, IAM, storage, scaling, monitoring, cost) by running scripts/V49_verify.sh.
#
#   - Manual: Actions > V49 verify > Run workflow
#   - Daily 07:30 Swedish time if the repository variable ENABLE_DAILY_VERIFY = true
#
# A failed check makes the run red, and GitHub e-mails you about failed runs.
# The report is shown on the run's summary page and saved as an artifact.
# The AWS account ID is masked in the logs and redacted from the report (public repository).
name: V49 verify

on:
  workflow_dispatch:
    inputs:
      instance_tests:
        description: "Also test on a web server via Systems Manager (EFS mounted, no keys, backup write/no delete)"
        type: boolean
        required: false
        default: true
  schedule:
    - cron: "30 6 * * *"   # 06:30 UTC = 07:30 Swedish time (winter)

permissions:
  id-token: write
  contents: read

concurrency:
  group: v49-nordvik-deploy
  cancel-in-progress: false

defaults:
  run:
    working-directory: V49_Examination

jobs:
  verify:
    # Runs from main without the "production" environment, so the daily check needs no approval
    if: github.event_name != 'schedule' || vars.ENABLE_DAILY_VERIFY == 'true'
    runs-on: ubuntu-latest
    env:
      AWS_REGION: eu-north-1
      DB_MULTI_AZ: ${{ vars.DB_MULTI_AZ || 'true' }}
      CONFIG_FILE: /dev/null
    steps:
      - uses: actions/checkout@v5

      - name: AWS credentials via OIDC (no stored keys)
        uses: aws-actions/configure-aws-credentials@v5
        with:
          role-to-assume: ${{ vars.AWS_DEPLOY_ROLE_ARN }}
          aws-region: eu-north-1
          role-session-name: github-v49-verify-${{ github.run_id }}
          mask-aws-account-id: true

      - name: Verify the environment
        env:
          INSTANCE_TESTS: ${{ github.event_name == 'schedule' || github.event.inputs.instance_tests == 'true' }}
        run: |
          if [ "$INSTANCE_TESTS" = "true" ]; then
            bash scripts/V49_verify.sh
          else
            bash scripts/V49_verify.sh --skip-instance-tests
          fi

      - name: Show report on the summary page
        if: always()
        run: |
          for report in docs/verification-*.md; do
            if [ -f "$report" ]; then cat "$report" >> "$GITHUB_STEP_SUMMARY"; fi
          done

      - name: Save report
        if: always()
        uses: actions/upload-artifact@v5
        with:
          name: v49-verification-report-${{ github.run_number }}
          path: V49_Examination/docs/verification-*.md
          if-no-files-found: ignore
          retention-days: 30
```

### *__.github/workflows/V49_resilience.yml__*

```yaml
# V49 Examination - behaviour tests against the running Nordvik environment:
# backup, alarms (CPU/memory/disk e-mails), scaling under month-end load, self-healing (crashed service,
# failing server replaced) and loss of an Availability Zone.
#
# These tests CHANGE the environment on purpose (load, stressed servers, terminated servers,
# optional database failover). Manual only, runs in the protected "production" environment.
# The report is shown on the run's summary page and saved as an artifact.
name: V49 resilience tests

on:
  workflow_dispatch:
    inputs:
      test:
        description: "Which test to run"
        type: choice
        required: true
        default: all
        options: [all, backup, alarms, load, self-healing, az-failure]
      with_db_failover:
        description: "AZ failure: also force an RDS Multi-AZ failover"
        type: boolean
        required: false
        default: true

permissions:
  id-token: write
  contents: read

concurrency:
  group: v49-nordvik-deploy
  cancel-in-progress: false

defaults:
  run:
    working-directory: V49_Examination

jobs:
  resilience:
    runs-on: ubuntu-latest
    environment: production
    timeout-minutes: 150
    env:
      AWS_REGION: eu-north-1
      DB_MULTI_AZ: ${{ vars.DB_MULTI_AZ || 'true' }}
      CONFIG_FILE: /dev/null
    steps:
      - uses: actions/checkout@v5

      - name: AWS credentials via OIDC (no stored keys)
        uses: aws-actions/configure-aws-credentials@v5
        with:
          role-to-assume: ${{ vars.AWS_DEPLOY_ROLE_ARN }}
          aws-region: eu-north-1
          role-duration-seconds: 7200
          mask-aws-account-id: true
          role-session-name: github-v49-resilience-${{ github.run_id }}

      - name: Run tests
        env:
          TEST: ${{ github.event.inputs.test }}
          WITH_DB: ${{ github.event.inputs.with_db_failover }}
        run: |
          DB_FLAG=""
          if [ "$WITH_DB" = "true" ] && [ "$DB_MULTI_AZ" = "true" ]; then DB_FLAG="--with-db-failover"; fi
          bash scripts/V49_resilience-test.sh "$TEST" $DB_FLAG

      - name: Show report on the summary page
        if: always()
        run: |
          for report in docs/resilience-*.md docs/verification-*.md; do
            if [ -f "$report" ]; then { cat "$report"; echo; } >> "$GITHUB_STEP_SUMMARY"; fi
          done

      - name: Save reports
        if: always()
        uses: actions/upload-artifact@v5
        with:
          name: v49-resilience-report-${{ github.run_number }}
          path: |
            V49_Examination/docs/resilience-*.md
            V49_Examination/docs/verification-*.md
          if-no-files-found: ignore
          retention-days: 30
```

### *__.github/workflows/V49_destroy.yml__*

```yaml
# V49 Examination - removes the whole Nordvik environment to stop all costs.
# Manual only, with three safety catches:
#   1. You must type the project name ("nordvik") in the confirm field
#   2. The job runs in the "production" environment (waits for your approval if you added a reviewer)
#   3. Only one deploy/destroy can run at a time (shared concurrency group)
#
# The GitHub deploy role (stack 07) is kept so the environment can be deployed again from GitHub.
# Remove it from your own computer with: V49_Examination/scripts/V49_destroy.sh
name: V49 destroy

on:
  workflow_dispatch:
    inputs:
      confirm:
        description: 'Type "nordvik" to delete the whole environment'
        required: true
        default: ""
      delete_snapshots:
        description: "Also delete the final RDS snapshot (otherwise kept)"
        type: boolean
        required: false
        default: false

permissions:
  id-token: write
  contents: read

concurrency:
  group: v49-nordvik-deploy
  cancel-in-progress: false

defaults:
  run:
    working-directory: V49_Examination

jobs:
  destroy:
    if: github.event.inputs.confirm == 'nordvik'
    runs-on: ubuntu-latest
    environment: production
    env:
      AWS_REGION: eu-north-1
      CONFIG_FILE: /dev/null
    steps:
      - uses: actions/checkout@v5

      - name: AWS credentials via OIDC (no stored keys)
        uses: aws-actions/configure-aws-credentials@v5
        with:
          role-to-assume: ${{ vars.AWS_DEPLOY_ROLE_ARN }}
          aws-region: eu-north-1
          role-duration-seconds: 7200
          mask-aws-account-id: true
          role-session-name: github-v49-destroy-${{ github.run_id }}

      - name: Destroy
        env:
          DELETE_SNAPSHOTS: ${{ github.event.inputs.delete_snapshots }}
        run: |
          ARGS="--yes --keep-github"
          if [ "$DELETE_SNAPSHOTS" = "true" ]; then ARGS="$ARGS --delete-snapshots"; fi
          # shellcheck disable=SC2086 - word splitting of the argument list is intended
          bash scripts/V49_destroy.sh $ARGS

  wrong-confirmation:
    if: github.event.inputs.confirm != 'nordvik'
    runs-on: ubuntu-latest
    steps:
      - name: Stop
        run: |
          echo "Nothing was deleted - type exactly: nordvik"
          exit 1
```

### *__.gitignore (roten av repot)__*

```gitignore
# ---------------------------------------------------------------------------
# Keys and credentials
# ---------------------------------------------------------------------------
*.pem
*.ppk
*.key
id_rsa
id_rsa.pub
id_*
.aws/
credentials
*accessKeys*.csv
*_credentials.csv

# ---------------------------------------------------------------------------
# Local settings (e-mail, IP addresses, account details)
# Patterns with **/ match in every week folder, e.g. V49_Examination/config/
# ---------------------------------------------------------------------------
.env
.env.*
*.local.*
**/config/*.env
!**/config/*.env.example

# ---------------------------------------------------------------------------
# Verification output (contains account ID and public IP)
# ---------------------------------------------------------------------------
V4*_verifiering_*.txt
**/docs/verification-*.md

# ---------------------------------------------------------------------------
# WordPress and backups downloaded from the servers / S3
# ---------------------------------------------------------------------------
wp-config.php
wp-content/
backup/
restore/
*.sql
*.sql.gz
*.tar.gz

# ---------------------------------------------------------------------------
# Build folders from the weekly scripts
# ---------------------------------------------------------------------------
.v42_build/
.v43_build/
.v44_build/
.v45_build/
.v46_build/
.v47_build/
.v48_build/
.v49_build/

# ---------------------------------------------------------------------------
# Logs, temporary files, Python and editors
# ---------------------------------------------------------------------------
*.log
*.bak
*.tmp
*.swp
__pycache__/
*.pyc
.venv/
.vscode/
.idea/
.DS_Store
Thumbs.db
desktop.ini
```

### *__.gitattributes (roten av repot)__*

```gitattributes
# Shell scripts and YAML must keep Unix line endings (LF) - bash and CloudFormation break on CRLF
*.sh      text eol=lf
*.yml     text eol=lf
*.yaml    text eol=lf
*.env     text eol=lf
*.example text eol=lf
```

## *__2. Dokumentation__*
 
Hela miljön skapas från nio CloudFormation-mallar i `infra/` med `scripts/V49_deploy.sh`, antingen lokalt eller från GitHub Actions (workflow `V49 deploy`). Värden som varierar (e-post, admin-nät, storlekar, antal servrar, på/av-val för kostnad) sätts i `config/nordvik.env`, som inte versionshanteras (mall: `config/nordvik.env.example`), eller som repository-variabler i GitHub. Region: __eu-north-1 (Stockholm)__. Alla resurser heter `nordvik-<syfte>` och stackarna taggas `Project=nordvik`, `Company=Nordvik Fastigheter AB`, `Owner=03timnor` och `ManagedBy=CloudFormation`.

### *__Så körs miljön__*
 
#### *__Förutsättningar__*
 
| Behövs | Till |
|---|---|
| AWS CLI v2 med administratörsbehörighet | alla script |
| Bash (Git Bash på Windows) | alla script |
| `cfn-lint` och `shellcheck` (valfritt) | `V49_validate.sh` – hoppas över om de saknas |
| GitHub CLI `gh` (valfritt) | hämta rapporter och körningar från GitHub |
 
Alla kommandon körs från mappen `V49_Examination/`.
 
#### *__Inställningar (en gång)__*
 
```bash
cp config/nordvik.env.example config/nordvik.env
```
 
Fyll i `ALERT_EMAIL` (driftmailet). `ADMIN_CIDR` kan lämnas tom – då används datorns egen publika IP. `config/nordvik.env` ignoreras av git och hamnar aldrig i repot. Efter första deployen kommer ett mail från AWS SNS som måste bekräftas, annars når larmen inte fram.
 
#### *__Mallarna__*
 
Mallarna i `infra/` körs inte var för sig. `V49_deploy.sh` driftsätter dem med `aws cloudformation deploy` i rätt ordning (08 → 00 → 06), med parametrar från `config/nordvik.env`. Budgetmallen deployas till us-east-1, alla andra till eu-north-1. En mall som inte har ändrats lämnas orörd.
 
#### *__Scripten__*
 
| Script | Kommando | När |
|---|---|---|
| `V49_validate.sh` | `bash scripts/V49_validate.sh` (`--offline` utan AWS) | före varje deploy |
| `V49_deploy.sh` | `bash scripts/V49_deploy.sh` – alla stackar · `bash scripts/V49_deploy.sh app monitoring` – bara de angivna · `bash scripts/V49_deploy.sh github` – GitHub-rollen (en gång) | bygga eller uppdatera miljön |
| `V49_verify.sh` | `bash scripts/V49_verify.sh` (`--skip-instance-tests` utan kontrollerna på servern) | efter deploy, ändrar inget |
| `V49_resilience-test.sh` | `bash scripts/V49_resilience-test.sh all --with-db-failover` – eller bara `backup`, `alarms`, `load`, `self-healing`, `az-failure` | testa beteendet, __ändrar miljön__ (`all` tog cirka 45–60 min i testerna) |
| `V49_load-test.sh` | `bash scripts/V49_load-test.sh 120 20 5` (besökare, minuter, lästid i s, `0` = stress) | lasttest separat |
| `V49_alarm-test.sh` | `bash scripts/V49_alarm-test.sh all --wait` (eller `cpu`, `memory`, `disk`) · `status` visar larmen | testa larmen separat |
| `V49_self-healing-test.sh` | `bash scripts/V49_self-healing-test.sh` | testa självläkning separat |
| `V49_az-failure-test.sh` | `bash scripts/V49_az-failure-test.sh --with-db-failover` | testa AZ-bortfall separat |
| `V49_backup-now.sh` | `bash scripts/V49_backup-now.sh` | ta en backup direkt |
| `V49_create-iam-users.sh` | `bash scripts/V49_create-iam-users.sh it-ops anna.lind erik.berg` · `… consultant konsult.namn` | när personerna ska ha åtkomst |
| `V49_set-admin-cidr.sh` | `bash scripts/V49_set-admin-cidr.sh` – egen IP · `bash scripts/V49_set-admin-cidr.sh 198.51.100.0/24` – kontorsnätet | när IP:n ändras, och vid överlämning |
| `V49_destroy.sh` | `bash scripts/V49_destroy.sh` (frågar om bekräftelse) · `--delete-snapshots` raderar även sista RDS-snapshoten | riva miljön |
| `V49_lib.sh` | körs inte själv – läses in av de andra scripten | – |
 
#### *__GitHub Actions (förberedelse en gång)__*
 
1. Skapa GitHub-rollen lokalt: `bash scripts/V49_deploy.sh github`. Värdet `GitHubDeployRoleArn` skrivs ut.
2. __Settings → Environments:__ skapa `production` och begränsa den till branch `main`.
3. __Settings → Secrets and variables → Actions → Variables:__ lägg in `AWS_DEPLOY_ROLE_ARN` (värdet från steg 1), `ALERT_EMAIL` och `ADMIN_CIDR`.
 
Inga hemligheter eller AWS-nycklar läggs i GitHub – workflows loggar in med OIDC.
 
#### *__Workflows__*
 
Manuella workflows startas under __Actions → workflow → Run workflow__.
 
| Workflow | Startas | Val vid start |
|---|---|---|
| `V49 validate` | automatiskt vid push och pull request som rör V49 (kan också köras manuellt) | – |
| `V49 deploy` | manuellt | `stacks`: tomt = alla, annars till exempel `app monitoring` |
| `V49 verify` | manuellt | `instance_tests`: med eller utan kontrollerna på en server |
| `V49 resilience tests` | manuellt | `test`: `all`, `backup`, `alarms`, `load`, `self-healing`, `az-failure` · `with_db_failover` |
| `V49 destroy` | manuellt | `confirm`: skriv `nordvik` · `delete_snapshots`: radera sista RDS-snapshoten |
 
`V49 deploy` (måndagar) och `V49 verify` (dagligen) kan även köras schemalagt om repository-variablerna `ENABLE_WEEKLY_REFRESH` respektive `ENABLE_DAILY_VERIFY` sätts till `true`. Rapporterna från verify och resilience sparas som artefakter i körningen.
 
#### *__Vanlig ordning__*
 
1. `validate` → 2. `deploy` → 3. bekräfta SNS-mailet → 4. `verify` → 5. `resilience tests` → 6. `destroy` när miljön inte behövs.
 
> *__OBS – labbmiljön byggdes och revs via GitHub Actions.__*
> Under labbet driftsattes, verifierades, testades och revs miljön med workflows (`V49 deploy`, `V49 verify`,
> `V49 resilience tests` och `V49 destroy`). Undantaget är GitHub-stacken `nordvik-github` (OIDC-providern och
> `nordvik-github-deploy-role`), som skapades och raderades lokalt från VS Code (Git Bash) med
> `bash scripts/V49_deploy.sh github` respektive `bash scripts/V49_destroy.sh`. Det går inte att göra från GitHub:
> workflows loggar in i AWS med just den rollen, så den måste finnas innan första körningen, och en roll kan inte
> radera sig själv medan den används. Därför kör `V49 destroy` med `--keep-github` och lämnar stacken kvar.
 
### *__Centrala AWS-tjänster__*
 
#### *__Compute__*
 
| Tjänst | Vad det är | I Nordviks miljö |
|---|---|---|
| EC2 | virtuella servrar med valfritt operativsystem och storlek | webbservrarna (t3.micro) och NAT-instansen (t4g.micro) |
| AMI och launch template | AMI = avbilden servern startar från. Launch template = mall för hur en server startas (AMI, typ, nätverk, roll, user data) | Amazon Linux 2023 + `nordvik-web-lt`, så att alla servrar byggs identiskt |
| Auto Scaling | startar och avslutar servrar efter last, schema och hälsa | `nordvik-web-asg`, 2–6 servrar i två AZ |
| Lambda | kod som körs vid en händelse, utan servrar, betalning per anrop | hälso- och backupkontrollen |
| ECS / Fargate | kör containrar, med eller utan egna servrar | används inte än – nästa steg i cloud native-strategin |
 
#### *__Network__*
 
| Tjänst | Vad det är | I Nordviks miljö |
|---|---|---|
| VPC och subnät | eget isolerat nätverk, uppdelat i subnät per AZ | 10.0.0.0/16 med publika, app- och data-subnät i två AZ |
| Internet gateway och NAT | IGW = väg in och ut för publika subnät. NAT = bara utgående trafik för privata subnät | IGW för ALB, NAT-instans för webbservrarnas uppdateringar |
| Route tables | bestämmer vart trafiken från ett subnät går | data-nivån saknar helt väg till internet |
| Security groups | brandvägg per resurs, stateful, bara tillåt-regler | kedjan alb → web → db/efs |
| Network ACL | brandvägg per subnät, stateless, tillåt- och neka-regler | andra lagret, framför allt för data-nivån |
| Elastic Load Balancing (ALB) | fördelar HTTP-trafik över friska servrar i flera AZ | `nordvik-alb`, även spärr av wp-admin i kanten |
| VPC endpoints | privat väg till AWS-tjänster utan internet | S3 gateway endpoint för backup och paket |
| VPC flow logs | loggar trafik i VPC:n | avvisad trafik till CloudWatch |
| Route 53, CloudFront | DNS respektive CDN | används inte än (ingen domän) – del av cloud native-strategin |
 
#### *__Storage__*
 
| Tjänst | Typ | Egenskaper | I Nordviks miljö |
|---|---|---|---|
| EBS | blocklagring | disk till __en__ server i en AZ, raderas när servern avslutas | rotdisken (8 GiB gp3, krypterad) |
| EFS | fillagring (NFS) | delas av många servrar i flera AZ, växer automatiskt | `wp-content` (uppladdningar, teman, tillägg), cirka 20 GB |
| S3 | objektlagring | obegränsad, mycket hållbar, livscykel och versionshantering | backuper i 30 dagar, CloudTrail-loggar |
| RDS | hanterad databas | AWS sköter installation, patchar, backup och failover | MariaDB Multi-AZ, cirka 2 GB |
 
Uppdelningen gör servrarna __tillståndslösa__: inget som måste sparas ligger på EBS, så en server kan bytas ut när som helst utan att data går förlorad.
 
### *__Virtualiseringsnivåerna__*
 
| Nivå | Vad som virtualiseras | Kunden (Nordvik) ansvarar för | AWS-tjänst | Start | Betalning |
|---|---|---|---|---|---|
| Virtuell maskin (VM) | hårdvaran – varje VM har eget operativsystem ovanpå en hypervisor (Nitro) | operativsystem, patchar, runtime, applikation | EC2 | minuter | per sekund som servern körs |
| Container | operativsystemet – containrar delar värdens kärna men är isolerade processer | image med runtime och applikation | ECS, EKS, Fargate | sekunder | per server (ECS på EC2) eller per container och sekund (Fargate) |
| Serverless | allt utom koden – AWS sköter servrar, skalning och tillgänglighet | bara funktionens kod | Lambda | millisekunder till sekunder | per anrop och körtid |
 
- __Ju högre nivå, desto mindre drift men mindre kontroll:__ en VM kan köra vad som helst men måste patchas. Serverless kräver ingen drift men passar bara korta, tillståndslösa jobb (max 15 minuter per anrop).
- __I Nordviks miljö används två nivåer:__ VM för WordPress, som är en långlivad applikation som läser och skriver filer, och serverless för kontrollerna, som körs några sekunder åt gången. Containrar är nästa steg (se cloud native-strategin).
 
### *__Varför central monitorering är väsentlig i en skalbar miljö__*
 
- - __Servrarna är tillfälliga:__ under testdagen startade Auto Scaling totalt 20 servrar (som mest 5 samtidigt i stresstestet), och de flesta finns inte kvar. Loggar och mätvärden måste därför ligga centralt i CloudWatch.
- __CPU styr skalningen:__ target tracking håller CPU runt 60 %. Larmet vid 70 % visar när skalningen inte hinner med.
- __Minne och disk syns inte utifrån:__ CloudWatch-agenten mäter dem inifrån. Rätt mått är avgörande – `mem_used_percent` visade 72 % på en server som var 89 % full.
- __Fel kan finnas på vilken server som helst:__ central loggning söker i alla servrar på en gång.
- __Besökarens perspektiv:__ Lambda-kontrollen anropar portalen utifrån och visade att den svarade under alla tester.
- __Snabb reaktion:__ larmen mailade driften 1–3 minuter efter att belastningen började.
- __Planering och spårbarhet:__ mätvärden visar hur data och last växer, och CloudTrail och flow logs visar vem som gjorde vad och vad som blockerades.

### *__Stackar (lager)__*
 
| # | Stack | Mall | Region | Innehåll | Resurser |
|---|---|---|---|---|---|
| 08 | `nordvik-budget` | `V49_08-budget.yaml` | us-east-1 | månadsbudget 120 USD med tre e-postlarm | 1 |
| 00 | `nordvik-foundation` | `V49_00-foundation.yaml` | eu-north-1 | SNS-ämne för driftlarm (e-post), CloudTrail (multi-region, loggvalidering) + bucket | 5 |
| 01 | `nordvik-network` | `V49_01-network.yaml` | eu-north-1 | VPC, 6 subnät i 2 AZ, 3 route tables, internet gateway, S3 gateway endpoint, 3 NACL:er (16 regler), NAT-instans med självläkningslarm, VPC flow logs | 56 |
| 02 | `nordvik-security` | `V49_02-security.yaml` | eu-north-1 | 4 kedjade security groups (alb → web → db/efs) | 7 |
| 03 | `nordvik-data` | `V49_03-data.yaml` | eu-north-1 | RDS MariaDB Multi-AZ, EFS + 2 mount targets, backup-bucket, 2 genererade hemligheter, 2 logggrupper | 11 |
| 04 | `nordvik-iam` | `V49_04-iam.yaml` | eu-north-1 | 3 roller (webbserver, IT-drift, konsult), instansprofil, 2 grupper, självbetjäningspolicy, backup-bucketens policy | 8 |
| 05 | `nordvik-app` | `V49_05-app.yaml` | eu-north-1 | ALB + target group + lyssnare + 4 regler, launch template, Auto Scaling-grupp, target tracking, 2 schemalagda åtgärder, veckopatchning (SSM), 5 logggrupper | 18 |
| 06 | `nordvik-monitoring` | `V49_06-monitoring.yaml` | eu-north-1 | 12 larm, metrikfilter, 2 Lambda-kontroller med EventBridge-scheman, dashboard | 24 |
| 07 | `nordvik-github` | `V49_07-github-oidc.yaml` | eu-north-1 | OIDC-provider för GitHub Actions och deploy-rollen (inga nycklar i GitHub) | 2 |
 
Lagren driftsätts i ordning 08 → 00 → 06 och raderas i omvänd ordning. Varje lager exporterar sina id:n (`nordvik-<Nyckel>`) och nästa lager importerar dem. Stack 07 skapas en gång lokalt och lämnas kvar vid destroy från GitHub, eftersom det är workflowens egen identitet. Antalet resurser gäller standardinställningarna; valbara resurser (NAT Gateway, HTTPS-lyssnare, WAF) skapas bara när de slås på.
 
__Budget-stacken ligger i us-east-1__ eftersom resursen `AWS::Budgets::Budget` bara finns där. Budgeten gäller hela kontot och innehåller ingen Nordvik-data.
 
__Retain och snapshot:__ backup-bucketen och CloudTrail-bucketen har `DeletionPolicy: Retain` och databasen `Snapshot`, så att data inte försvinner av misstag. `V49_destroy.sh` tömmer och raderar bucketarna och kan radera den sista snapshoten (`--delete-snapshots`).
 
### *__Arkitektur i korthet__*
 
| Nivå | Tjänst | Placering | Nås från |
|---|---|---|---|
| Kant | Application Load Balancer (+ valfri WAF) | publika subnät, 2 AZ | internet, port 80 (443 med certifikat) |
| Applikation | EC2 t3.micro i Auto Scaling-grupp (2–6) | privata app-subnät, 2 AZ | bara ALB |
| Data | RDS MariaDB Multi-AZ, EFS | privata data-subnät, 2 AZ, ingen väg till internet | bara webbservrarna |
| Backup | S3 `nordvik-backup-03timnor-01` | regional tjänst, via S3 gateway endpoint | webbservrarna (läsa och skriva, inte radera) och IT-drift |
| Utgående | NAT-instans t4g.micro | publikt subnät a | webbservrarna (80/443) |
| Drift | Systems Manager, CloudWatch, Lambda, SNS | regionala tjänster | IT-drift via roll med MFA och admin-nät |
 
### *__Nätverk__*
 
| Subnät | CIDR | AZ | Typ | Route table | Innehåll |
|---|---|---|---|---|---|
| public-a | 10.0.0.0/24 | eu-north-1a | publikt | public | ALB-nod, NAT-instans |
| public-b | 10.0.1.0/24 | eu-north-1b | publikt | public | ALB-nod |
| app-a | 10.0.10.0/24 | eu-north-1a | privat | app | webbservrar |
| app-b | 10.0.11.0/24 | eu-north-1b | privat | app | webbservrar |
| data-a | 10.0.20.0/24 | eu-north-1a | privat | data | RDS (primär eller standby), EFS mount target |
| data-b | 10.0.21.0/24 | eu-north-1b | privat | data | RDS (primär eller standby), EFS mount target |
 
VPC: `10.0.0.0/16`, DNS-stöd och DNS-namn på. Ingen publik IP tilldelas automatiskt (`MapPublicIpOnLaunch: false`). Alla CIDR är parametrar.
 
| Route table | Rutter |
|---|---|
| public (public-a, public-b) | 10.0.0.0/16 → local · 0.0.0.0/0 → internet gateway |
| app (app-a, app-b) | 10.0.0.0/16 → local · 0.0.0.0/0 → NAT-instansen · S3 prefix list → gateway endpoint |
| data (data-a, data-b) | 10.0.0.0/16 → local (ingen väg till internet alls) |
 
__S3 gateway endpoint:__ gratis. Backuper och Amazon Linux paketförråd når S3 utan att gå via NAT.
 
__NAT:__ `NatType=Instance` (standard) ger en NAT-instans `t4g.micro` (Graviton, Free Tier) med iptables MASQUERADE, IMDSv2, krypterad disk och bara Session Manager-rättigheter. Två larm gör den självläkande: `nordvik-nat-auto-recover` flyttar den till ny hårdvara vid fel i AWS systemkontroll och `nordvik-nat-auto-reboot` startar om den vid fel i instanskontrollen. `NatType=Gateway` ger i stället en hanterad NAT Gateway (cirka 35 USD/månad).
 
__VPC flow logs:__ avvisad trafik (`REJECT`), 10 minuters aggregering, till `/nordvik/vpc/flow-logs` (30 dagar). Under testdagen avvisades cirka 1 900 anslutningar i timmen, främst portskanningar från internet.
 
#### *__Security groups (stateful)__*
 
| Security group | In | Ut |
|---|---|---|
| `nordvik-alb-sg` | tcp 80, 443 från 0.0.0.0/0 | tcp 80 till web-sg |
| `nordvik-web-sg` | tcp 80 från alb-sg (__ingen port 22__) | tcp 443, 80 till 0.0.0.0/0 (via NAT) · tcp 3306 till db-sg · tcp 2049 till efs-sg |
| `nordvik-db-sg` | tcp 3306 från web-sg | endast 127.0.0.1/32 (inget ut) |
| `nordvik-efs-sg` | tcp 2049 från web-sg | endast 127.0.0.1/32 (inget ut) |
| `nordvik-nat-sg` | tcp 80, 443 från app-a och app-b | tcp 80, 443 till 0.0.0.0/0 |
 
Bakom ALB:n tar varje nivå bara emot trafik från nivån framför, och källan anges som ett security group-id, inte som en IP-adress.
 
#### *__Network ACL:er (stateless, första träff gäller)__*
 
| NACL | Riktning | Regel | Protokoll / port | Källa / mål |
|---|---|---|---|---|
| `nordvik-public-nacl` | IN | 100 ALLOW | tcp 80 | 0.0.0.0/0 |
| | IN | 110 ALLOW | tcp 443 | 0.0.0.0/0 |
| | IN | 120 ALLOW | tcp 1024–65535 | 0.0.0.0/0 |
| | IN | 130 ALLOW | udp 1024–65535 | 0.0.0.0/0 |
| | UT | 100 ALLOW | alla | 0.0.0.0/0 |
| `nordvik-app-nacl` | IN | 100 ALLOW | tcp 80 | public-a (10.0.0.0/24) |
| | IN | 101 ALLOW | tcp 80 | public-b (10.0.1.0/24) |
| | IN | 120 ALLOW | tcp 1024–65535 | 0.0.0.0/0 (svarstrafik) |
| | IN | 130 ALLOW | udp 1024–65535 | 0.0.0.0/0 (svarstrafik) |
| | UT | 100 ALLOW | alla | 0.0.0.0/0 |
| `nordvik-data-nacl` | IN | 100 ALLOW | tcp 3306 | app-a (10.0.10.0/24) |
| | IN | 101 ALLOW | tcp 3306 | app-b (10.0.11.0/24) |
| | IN | 110 ALLOW | tcp 2049 | app-a |
| | IN | 111 ALLOW | tcp 2049 | app-b |
| | UT | 100 ALLOW | tcp 1024–65535 | app-a |
| | UT | 101 ALLOW | tcp 1024–65535 | app-b |
| alla | IN/UT | * DENY | alla | 0.0.0.0/0 |
 
### *__Beräkning (compute)__*
 
#### *__Lastbalanserare och target group__*
 
| Egenskap | Värde |
|---|---|
| ALB | `nordvik-alb`, application, internet-facing, IPv4, noder i public-a + public-b, alb-sg |
| Lyssnare 80 | HTTP → target group (med certifikat: omdirigering 301 till HTTPS) |
| Lyssnare 443 | skapas bara om `CertificateArn` anges: `ELBSecurityPolicy-TLS13-1-2-2021-06` (TLS 1.2 + 1.3) |
| Attribut | ogiltiga headers släpps, desync-skydd `defensive`, idle timeout 60 s |
| Target group | `nordvik-web-tg`, HTTP 80, typ instance, algoritm `least_outstanding_requests` |
| Hälsokontroll | `GET /healthz.php` var 15 s, timeout 5 s, frisk efter 2 OK, ur rotation efter 3 fel, kräver HTTP 200 |
| Deregistration delay | 30 s |
| WAF (valfri, `EnableWaf`) | AWS managed rules: Common, KnownBadInputs, WordPress, samt max 1 000 anrop per IP och 5 minuter |
 
`/healthz.php` visar bara att Apache och PHP svarar på servern. Den anropar inte databasen, så ett databasfel gör inte att alla servrar byts ut i onödan. Hela portalen kontrolleras i stället utifrån av Lambda-hälsokontrollen.
 
#### *__Lyssnarregler (åtkomst begränsas i kanten, innan trafiken når en server)__*
 
| Prioritet | Villkor | Åtgärd |
|---|---|---|
| 10 | `/wp-admin/admin-ajax.php` | vidarebefordra (behövs för besökarfunktioner) |
| 20 | `/wp-admin`, `/wp-admin/*`, `/wp-login.php`, `/xmlrpc.php` __och__ källa = admin-nätet | vidarebefordra |
| 30 | samma sökvägar från alla andra nät | 403 "Administrative access is only allowed from the Nordvik office network." |
| 40 | `/wp-config.php*`, `/.ht*`, `/readme.html`, `/license.txt`, `/wp-content/debug.log` | 404 "Not found" |
| standard | allt annat | vidarebefordra till `nordvik-web-tg` |
 
#### *__Auto Scaling-grupp__*
 
| Egenskap | Värde |
|---|---|
| Namn | `nordvik-web-asg` |
| Min / max | 2 / 6 (minst en server per AZ) |
| Subnät | app-a + app-b (två AZ) |
| Hälsokontroll | ELB, grace period 600 s |
| Default instance warmup | 300 s |
| Gruppmetrik | på, 1 minut |
| Skalning (target tracking) | `ASGAverageCPUUtilization` runt 60 %, alltså under larmgränsen 70 % |
| Månadsskiftet (schemalagt, Europe/Stockholm) | den 25:e kl. 06:00: min 4 · den 2:a kl. 23:00: min 2 |
| CreationPolicy | väntar på signal (`cfn-signal`) från 2 servrar, timeout 20 min |
| Rolling update | 1 server i taget, minst 2 i tjänst, väntar på signal (max 20 min) |
| Avisering | SNS om en server inte kan startas eller avslutas |
 
__Kapacitetsberäkning:__ en t3.micro klarar cirka 30 samtidiga besökare under 70 % CPU. Normal last (10–20) ryms på minimum 2 servrar. Vid månadsskiftet (upp mot 120) förvärms 4 servrar (4 × 30 = 120), och target tracking lägger till upp till 6 om lasten blir högre. Den schemalagda skalningen är proaktiv och target tracking reaktiv.
 
#### *__Launch template – webbservrar__*
 
| Egenskap | Värde |
|---|---|
| AMI | senaste Amazon Linux 2023 (x86_64), hämtas från SSM Parameter Store vid varje deploy |
| Instanstyp | t3.micro (Free Tier), detaljerad övervakning (1 minut) |
| Nyckelpar | __inget__ (åtkomst via Session Manager) |
| Metadata | IMDSv2 krävs, hop limit 1, instanstaggar i metadata |
| Disk | 8 GiB gp3, krypterad, raderas med instansen |
| Nätverk | ingen publik IP, privata app-subnät, web-sg |
| IAM | instansprofil `nordvik-web-profile` (roll `nordvik-web-role`) |
| Taggar | `Name=nordvik-web`, `Role=web`, `PatchGroup=nordvik-web` |
 
#### *__Uppstart (user data) – varje server byggs identiskt__*
 
| Steg | Gör |
|---|---|
| 1/8 | 1 GiB swap som marginal, installerar Apache, PHP 8 med tillägg, amazon-efs-utils, CloudWatch-agenten, cfn-bootstrap, MariaDB-klient och jq |
| 2/8 | monterar EFS på `/mnt/efs` med `tls,iam` |
| 3/8 | läser databasens inloggning från Secrets Manager via instansrollen och väntar tills databasen svarar (TLS) |
| 4/8 | installerar WP-CLI och WordPress från den officiella tarballen. `wp-content` pekar till EFS |
| 5/8 | skriver `wp-config.php` (lås på EFS så att två servrar inte gör det samtidigt). Den första servern installerar WordPress-siten och temat. Sidan "under konstruktion" skapas om den saknas, och varje start sätter `blog_public=0` (inte indexerad) |
| 6/8 | härdar Apache och PHP (dolda versioner, inga kataloglistningar, ingen PHP i uploads, säkerhetsheaders, `X-Robots-Tag: noindex, nofollow`), PHP-FPM med 6 workers, systemd `Restart=always` för httpd och php-fpm |
| 7/8 | konfigurerar CloudWatch-agenten (minne, disk, 5 loggfiler) och backup-timern |
| 8/8 | testar `/healthz.php` och skickar `cfn-signal`. Vid fel laddas loggen upp till `s3://…/files/bootstrap-failures/` |
 
#### *__Schemalagda jobb__*
 
| Jobb | Var | När | Gör |
|---|---|---|---|
| `nordvik-backup.timer` | varje webbserver | dagligen 01:30 UTC (+ upp till 15 min slump) | databasdump (gzip) till `db/<datum>/` och synk av `wp-content` till `files/` – bara EN server per dygn (lås och datummarkering på EFS) |
| `nordvik-web-weekly-patching` | Systems Manager State Manager | söndagar 03:00 UTC | `AWS-RunPatchBaseline` Install, en server i taget, ingen omstart. Nya servrar patchas direkt vid start |
| `nordvik-portal-healthcheck` | Lambda (EventBridge) | var 5:e minut | kontrollerar portalen utifrån |
| `nordvik-backup-check` | Lambda (EventBridge) | varje timme | mäter backupernas ålder |
| `V49 deploy` (valfri) | GitHub Actions | måndagar 04:00 UTC, om `ENABLE_WEEKLY_REFRESH=true` | deployar om app-stacken, så att servrarna rullas ut från den senaste patchade AMI:n |
 
### *__Data__*
 
#### *__Databas (RDS)__*
 
| Egenskap | Värde |
|---|---|
| Instans | `nordvik-db`, MariaDB 11.4 (LTS), db.t4g.micro |
| Lagring | 20 GiB gp3, växer automatiskt till 50 GiB, krypterad i vila |
| Placering | __Multi-AZ__ (standby i den andra AZ:n), subnet group data-a + data-b, ej publik, db-sg, port 3306 |
| Databas / användare | `wordpress` · masteranvändare `nordvikdbadmin` |
| Lösenord | genereras av Secrets Manager (32 tecken), finns aldrig i repot eller i script |
| Parametergrupp | `require_secure_transport=1` (TLS krävs), långsamma frågor > 2 s loggas, utf8mb4 |
| Automatisk backup | 1 dag (max på AWS Free plan), fönster 00:30–01:00 UTC, point-in-time restore |
| Underhåll | söndag 02:00–03:00 UTC, automatiska minor-uppgraderingar |
| Loggar | `error` och `slowquery` till CloudWatch (30 dagar) |
| Radering | `DeletionPolicy: Snapshot` (sista snapshot tas automatiskt) |
 
#### *__Delad lagring (EFS)__*
 
| Egenskap | Värde |
|---|---|
| Filsystem | krypterat i vila, General Purpose, Bursting throughput |
| Livscykel | filer som inte använts på 30 dagar flyttas till Infrequent Access, tillbaka vid första åtkomst |
| Mount targets | data-a + data-b, efs-sg |
| Filsystemspolicy | nekar all åtkomst utan TLS · tillåter bara IAM-behöriga klienter via mount target |
| Montering | `/mnt/efs` med `tls,iam`. Innehåller `wp-content` (teman, tillägg, uppladdningar), WordPress-nycklarna och lås |
| AWS Backup | __av med avsikt__ – filerna säkerhetskopieras till S3 av backup-timern, så att alla backuper ligger på ett ställe med samma skydd |
 
#### *__Backup (S3)__*
 
| Egenskap | Värde |
|---|---|
| Bucket | `nordvik-backup-03timnor-01` (användarnamn + löpnummer) |
| Kryptering | SSE-S3 (AES256) med bucket key |
| Publik åtkomst | helt blockerad, Object Ownership `BucketOwnerEnforced` |
| Versionshantering | på – en överskriven eller raderad fil kan återställas |
| Bucket policy | nekar radering och ändring av livscykel/versionshantering för servrarna och konsulten · nekar konsulten att läsa innehållet · nekar all åtkomst utan TLS |
 
| Prefix | Innehåll | Skrivs av | Livscykel |
|---|---|---|---|
| `db/<datum>/` | databasdumpar (`wordpress-<tid>.sql.gz`) | backup-timern | raderas efter 30 dagar |
| `files/wp-content/` | synkade filer | backup-timern | gamla versioner raderas efter 30 dagar |
| `files/last-backup.json` | tidpunkt för senaste filsynk | backup-timern | – |
| `files/bootstrap-failures/` | loggar från servrar som inte kunde starta | uppstartsscriptet | – |
| alla | ofullständiga uppladdningar, tomma delete-markörer | – | städas efter 7 dagar |
 
Kravet på 30 dagars backup uppfylls av S3 och inte av RDS automatiska backup, som bara får vara 1 dag på Free plan.
 
#### *__Hemligheter (Secrets Manager)__*
 
| Hemlighet | Skapas av | Innehåll | Läses av |
|---|---|---|---|
| RDS-inloggning | CloudFormation | `nordvikdbadmin` + 32 tecken | webbservrarna (uppstart och backup) |
| WordPress-administratör | CloudFormation | `nordvikadmin` + 24 tecken | första servern vid installationen |
 
### *__Behörigheter (IAM)__*
 
#### *__Tjänsteroller__*
 
| Roll | Antas av | Får | Får inte |
|---|---|---|---|
| `nordvik-web-role` | EC2 (webbservrarna, via `nordvik-web-profile`) | läsa de 2 projekthemligheterna · montera EFS · lista, läsa och skriva i backup-bucketen · mätvärden i `CWAgent` · loggar till `/nordvik/web/*` · Session Manager · `cfn-signal` till app-stacken | radera objekt eller versioner, ändra livscykel, versionshantering eller bucket policy (__explicit Deny__) |
| `nordvik-nat-role` | EC2 (NAT-instansen) | Session Manager | allt annat |
| `nordvik-flowlogs-role` | VPC flow logs (bara eget konto) | skriva till `/nordvik/vpc/flow-logs` | allt annat |
| `nordvik-healthcheck-lambda-role` | Lambda | mätvärden i `Nordvik/Portal`, egen logggrupp | allt annat |
| `nordvik-backupcheck-lambda-role` | Lambda | __lista__ backup-bucketen (inte läsa innehållet), mätvärden, egen logggrupp | läsa backupdata |
| `nordvik-github-deploy-role` | GitHub Actions via OIDC, bara repot `03timnor/AWS_MOV25` från `main` eller environment `production` | PowerUserAccess + IAM för `nordvik-*`-resurser | ändra sin egen roll · deploya utanför eu-north-1 (utom budget-stacken) |
 
Servrarna och Lambda-funktionerna får tillfälliga behörigheter från sina roller. __Inga åtkomstnycklar lagras på servrarna eller i GitHub.__
 
#### *__Människor (bara via grupper och roller)__*
 
| Grupp | Personer | Gruppen ger | Roll som antas | Villkor för att anta rollen |
|---|---|---|---|---|
| `nordvik-it-ops` | IT-drift (3) | `sts:AssumeRole` på IT-driftsrollen + eget lösenord och MFA | `nordvik-it-ops-admin` (max 4 h) | MFA __och__ admin-nätet (`aws:SourceIp`) |
| `nordvik-consultants` | extern konsult | `sts:AssumeRole` på konsultrollen + eget lösenord och MFA | `nordvik-consultant-readonly` (max 1 h) | MFA (eller External ID om konsulten använder ett eget AWS-konto) |
 
Användarna har inga egna rättigheter. Allt ligger i rollerna, och användare skapas med `V49_create-iam-users.sh` (engångslösenord, lösenordspolicy på minst 14 tecken, byte var 90:e dag). Grupperna är tomma i labbet.
 
| Roll | Får | Får inte (skyddsräcken) |
|---|---|---|
| `nordvik-it-ops-admin` | PowerUserAccess + IAMReadOnly · hantera IAM för `nordvik-*` (roller, profiler, policyer, användare, konsultgruppen) · Session Manager och Run Command från admin-nätet | ändra eller radera sin egen roll · arbeta utanför eu-north-1 (`DataMustStayInSweden`, utom globala tjänster och budget-stacken) · stänga av eller ändra CloudTrail · öppna skal eller köra kommandon från andra nät |
| `nordvik-consultant-readonly` | ViewOnlyAccess, CloudWatchReadOnlyAccess, AmazonEC2ReadOnlyAccess: se instanser, larm, dashboards och loggar | läsa S3-objekt, hemligheter och SSM-parametrar · Session Manager och Run Command · `ec2:GetPasswordData` · ansluta till databasen · `kms:Decrypt` · alla ändringar |
 
#### *__Behörighetsmatris__*
 
| Åtgärd | IT-drift | Konsult | Webbserver |
|---|---|---|---|
| Se instanser, larm, loggar | ✓ | ✓ | – |
| Starta, stoppa, byta servrar | ✓ | ✗ | ✗ |
| Uppdatera stackar | ✓ | ✗ | ✗ (bara `cfn-signal`) |
| Skal på server (Session Manager) | ✓ (bara från admin-nätet) | ✗ | – |
| Läsa databaslösenordet | ✓ | ✗ | ✓ (bara sina 2 hemligheter) |
| Läsa och skriva backup | ✓ | ✗ | ✓ |
| Radera backup | ✓ | ✗ | ✗ (Deny i roll __och__ bucket policy) |
| Arbeta utanför eu-north-1 | ✗ | – | – |
| Stänga av CloudTrail | ✗ | ✗ | ✗ |
| Ändra sin egen roll | ✗ | ✗ | ✗ |
 
GitHub-rollen (`nordvik-github-deploy-role`) har PowerUserAccess, eftersom den bygger och river hela miljön. Den begränsas i stället av __vem__ som kan anta den (bara workflows i repot från `main` eller environment `production`), av regionspärren och av att den inte kan ändra sin egen roll.

#### *__Verifiering av behörigheterna__*

Rollerna har testats på två sätt: med __IAM-policysimulatorn__ (AWS utvärderar rollens riktiga policyer och svarar `allowed`, `implicitDeny` = ingen policy tillåter, eller `explicitDeny` = en Deny-regel stoppar) och med __riktiga anrop__ från en webbserver som använder sin roll. Resultaten kommer från `docs/evidence/verification-2026-12-03.md`.

| Roll | Test | Metod | Förväntat | Resultat |
|---|---|---|---|---|
| `nordvik-web-role` | skriva backup (`s3:PutObject`) | simulering | tillåts | `allowed` – PASS |
| `nordvik-web-role` | radera backup (`s3:DeleteObject`) | simulering | nekas | `explicitDeny` – PASS |
| `nordvik-web-role` | inga lagrade nycklar på servern | riktigt anrop (`sts get-caller-identity` på servern) | servern använder sin instansroll | `assumed-role/nordvik-web-role/i-…` – PASS |
| `nordvik-web-role` | skriva till backup-bucketen | riktigt anrop från servern | lyckas | `write-ok` – PASS |
| `nordvik-web-role` | radera från backup-bucketen | riktigt anrop från servern | nekas | `delete-denied` – PASS |
| `nordvik-consultant-readonly` | lista instanser (`ec2:DescribeInstances`) | simulering | tillåts | `allowed` – PASS |
| `nordvik-consultant-readonly` | läsa loggar (`logs:FilterLogEvents`) | simulering | tillåts | `allowed` – PASS |
| `nordvik-consultant-readonly` | läsa backupdata (`s3:GetObject`) | simulering | nekas | `explicitDeny` – PASS |
| `nordvik-consultant-readonly` | stoppa en instans (`ec2:StopInstances`) | simulering | nekas | `implicitDeny` – PASS |
| `nordvik-it-ops-admin` | stoppa en instans (`ec2:StopInstances`) | simulering | tillåts | `allowed` – PASS |

Simuleringen visar vad policyerna tillåter. De riktiga anropen från servern visar att webbserverns roll också fungerar så i miljön. För IT-drift och konsulten gjordes inga riktiga anrop, eftersom rollerna kräver MFA och inga användare skapades i labbet – kravet på MFA och admin-nät vid inloggningen framgår av rollernas trust policy (se verifieringsbilderna).
 
### *__Monitorering__*
 
#### *__Mätvärden__*
 
| Källa | Mätvärden | Dimension |
|---|---|---|
| EC2 (utifrån, 1 minut) | CPU | Auto Scaling-gruppen |
| CloudWatch-agenten (inuti, var 60:e s) | `mem_used_percent`, `mem_available_percent`, `disk_used_percent` (`/`) | Auto Scaling-gruppen + instans |
| ALB | anrop, 5xx från servrarna, friska och osunda servrar | lastbalanserare, target group |
| Auto Scaling | antal i tjänst, önskat antal, min, max | gruppen |
| RDS | CPU, ledigt minne, ledig lagring | `nordvik-db` |
| Lambda-hälsokontroll | `PortalAvailable` (1/0), `ResponseTimeMs`, `AdminLockdownOk` (1/0) | – |
| Lambda-backupkontroll | `DbBackupAgeHours`, `FileBackupAgeHours` | – |
| Metrikfilter | `PhpFatalErrors` (`"PHP Fatal error"` i PHP-loggen) | – |
 
Minneslarmet använder `mem_available_percent` (kärnans MemAvailable). `mem_used_percent` räknar all sidcache som ledig och visade cirka 72 % på en server som i själva verket var 89 % full under testerna.
 
#### *__Larm → SNS `nordvik-ops-alerts` → driftmailet__*
 
| Larm | Mätvärde | Villkor | Saknad data | OK-mail |
|---|---|---|---|---|
| `nordvik-web-cpu-high` | EC2 CPU (max i gruppen) | > 70 % i 5 min | inte larm | ja |
| `nordvik-web-memory-high` | `MIN(mem_available_percent)` (Metrics Insights) | < 20 % ledigt (= > 80 % använt) i 5 min | inte larm | ja |
| `nordvik-web-disk-high` | `MAX(disk_used_percent)` för `/` (Metrics Insights) | > 80 % i 5 min | inte larm | ja |
| `nordvik-db-cpu-high` | RDS CPU (snitt) | > 70 % i 5 min | – | ja |
| `nordvik-db-disk-high` | RDS `FreeStorageSpace` (min) | < 4 GiB (= > 80 % av 20 GiB) | – | ja |
| `nordvik-db-memory-high` | RDS `FreeableMemory` (min) | < 64 MiB i 2 × 5 min | – | ja |
| `nordvik-alb-unhealthy-hosts` | ALB `UnHealthyHostCount` (max) | > 0 i 5 × 1 min | inte larm | ja |
| `nordvik-alb-5xx-errors` | `HTTPCode_Target_5XX_Count` (summa) | > 20 på 5 min | inte larm | nej |
| `nordvik-php-fatal-errors` | `PhpFatalErrors` (summa) | > 0 på 5 min | inte larm | nej |
| `nordvik-portal-unavailable` | `PortalAvailable` (min) | < 1 i 2 × 5 min | __larm__ | ja |
| `nordvik-admin-exposed` | `AdminLockdownOk` (min) | < 1 på 5 min (wp-admin nåbart utifrån) | inte larm | nej |
| `nordvik-backup-stale` | `DbBackupAgeHours` (max) | > 26 h | __larm__ | ja |
| `nordvik-nat-auto-recover` | NAT `StatusCheckFailed_System` | ≥ 1 i 2 × 1 min → __återställer instansen__ | – | nej |
| `nordvik-nat-auto-reboot` | NAT `StatusCheckFailed_Instance` | ≥ 1 i 3 × 1 min → __startar om instansen__ | – | nej |
 
Utöver dessa skapar target tracking två egna larm (`TargetTracking-nordvik-web-asg-AlarmHigh/AlarmLow`) som bara skalar gruppen och inte mailar. `AlarmLow` står normalt i ALARM när lasten är låg och gruppen är på minimum. Auto Scaling mailar dessutom om en server inte kan startas eller avslutas.
 
__SNS-ämne:__ `nordvik-ops-alerts`, e-postprenumeration (bekräftas en gång). Bara CloudWatch och EventBridge i det egna kontot får publicera, och bara över TLS.
 
#### *__Dashboard `nordvik-operations`__*
 
| Ruta | Visar |
|---|---|
| Web CPU % | högsta CPU i gruppen, med larmlinje 70 % |
| Web memory available % | lägsta lediga minne bland servrarna, med larmlinje 20 % |
| Web disk used % | högsta diskanvändning, med larmlinje 80 % |
| Servers in service | antal servrar i tjänst och friska servrar bakom ALB |
| Requests and 5xx | anrop och serverfel |
| Database CPU % | databasens CPU |
| External health check | `PortalAvailable` och `ResponseTimeMs` från Lambda |
| Alarms | status för 11 larm |
| Latest web server errors | Logs Insights: de senaste raderna från Apaches och PHP:s felloggar på alla servrar |
 
#### *__Central loggning (CloudWatch Logs)__*
 
| Logggrupp | Innehåll | Källa | Lagring |
|---|---|---|---|
| `/nordvik/web/httpd-access` | varje anrop | agenten, en ström per instans | 30 d |
| `/nordvik/web/httpd-error` | Apaches fellogg | agenten | 30 d |
| `/nordvik/web/php-error` | PHP-FPM:s fellogg (+ metrikfilter) | agenten | 30 d |
| `/nordvik/web/bootstrap` | uppstarten (user data) | agenten | 30 d |
| `/nordvik/web/backup` | backup-jobbet | agenten | 30 d |
| `/aws/rds/instance/nordvik-db/error` | databasens fellogg | RDS-export | 30 d |
| `/aws/rds/instance/nordvik-db/slowquery` | frågor som tar mer än 2 s | RDS-export | 30 d |
| `/aws/lambda/nordvik-portal-healthcheck` | en rad per kontroll | Lambda | 30 d |
| `/aws/lambda/nordvik-backup-check` | en rad per kontroll | Lambda | 30 d |
| `/nordvik/vpc/flow-logs` | avvisad nätverkstrafik | VPC flow logs | 30 d |
| CloudTrail (S3) | alla administrativa API-anrop (management events) i kontot, alla regioner, signerade loggfiler | CloudTrail | 90 d |
 
Logggrupperna skapas av CloudFormation innan servrarna startar, så att lagringstiden alltid är satt.
 
### *__Serverless__*
 
| Funktion | Startas av | Körmiljö | Gör |
|---|---|---|---|
| `nordvik-portal-healthcheck` | EventBridge, `rate(5 minutes)` | Python 3.12, arm64, 128 MB, timeout 30 s, utanför VPC:n | hämtar startsidan som en besökare (`PortalAvailable`, `ResponseTimeMs`) och kontrollerar att `/wp-admin/` ger 403 från internet (`AdminLockdownOk`) |
| `nordvik-backup-check` | EventBridge, `rate(1 hour)` | Python 3.12, arm64, 128 MB, timeout 60 s | listar backup-bucketen och publicerar åldern på senaste dump och filsynk i timmar (9999 = ingen backup) |
 
Portalen körs på EC2 enligt uppgiften, medan kontrollerna av hälsa och backup är serverlösa: de körs bara några sekunder i taget, kostar i praktiken inget och övervakar portalen utifrån, oberoende av servrarna.
 
### *__Script__*
 
| Script | Gör |
|---|---|
| `V49_lib.sh` | gemensamma funktioner och inställningar, körs inte själv (stackordning, stackutdata, admin-IP, körning på server via SSM) |
| `V49_deploy.sh` | skapar eller uppdaterar alla stackar i rätt ordning, eller bara de som anges (`app monitoring`, `github`). Rensar misslyckade stackar och tomma kvarlämnade buckets automatiskt |
| `V49_validate.sh` | cfn-lint, CloudFormation-validering mot AWS (hoppas över med `--offline`) och shellcheck |
| `V49_verify.sh` | 39 kontroller mot kraven (D1–D7, IaC, kostnad), inklusive kontroller på en server via Systems Manager. Ändrar inget. Skriver `docs/verification-<datum>.md` |
| `V49_resilience-test.sh` | kör beteendetesterna (`all`, `backup`, `alarms`, `load`, `self-healing`, `az-failure`) och skriver `docs/resilience-<datum>.md`. __Ändrar miljön med avsikt__ |
| `V49_load-test.sh` | simulerar besökare med curl: månadsskiftet (120 besökare med lästid) eller stress (ingen paus) |
| `V49_alarm-test.sh` | belastar CPU, minne och disk på en server via Run Command och väntar tills larmen går |
| `V49_self-healing-test.sh` | dödar Apache (systemd ska starta om det) och slår ut hälsokontrollen på en server (ALB och Auto Scaling ska ersätta den) |
| `V49_az-failure-test.sh` | tar bort en AZ ur Auto Scaling-gruppen, kan samtidigt tvinga en RDS-failover, mäter tillgängligheten och återställer |
| `V49_backup-now.sh` | kör backupen direkt och kontrollerar att den nådde S3 |
| `V49_create-iam-users.sh` | skapar användare i `nordvik-it-ops` eller `nordvik-consultants`, med engångslösenord och lösenordspolicy |
| `V49_set-admin-cidr.sh` | byter admin-nätet överallt där det används (ALB-regler, IT-driftsrollens trust policy och skalspärr). Utan argument: den egna publika IP:n. Vid överlämning: `198.51.100.0/24` |
| `V49_destroy.sh` | raderar allt i omvänd ordning efter bekräftelse, tömmer behållna buckets. `--yes`, `--keep-github`, `--delete-snapshots` |
 
### *__GitHub Actions__*
 
| Workflow | Startas | Environment | Gör |
|---|---|---|---|
| `V49 validate` | varje push och pull request som rör V49 | – | `V49_validate.sh --offline` (lint, ingen AWS-åtkomst) |
| `V49 deploy` | manuellt (val av stackar) · måndagar 04:00 UTC om `ENABLE_WEEKLY_REFRESH=true` | `production` | validerar, deployar och kör verify utan serverkontroller |
| `V49 verify` | manuellt · dagligen 06:30 UTC om `ENABLE_DAILY_VERIFY=true` | – | verify med eller utan serverkontroller, sammanfattning och rapport som artefakt |
| `V49 resilience tests` | manuellt (val av test, databas-failover) | `production` | resilienstesterna, max 150 min, rapport som artefakt |
| `V49 destroy` | manuellt, kräver att `nordvik` skrivs in | `production` | raderar allt utom `nordvik-github`, valfritt även sista snapshoten |
 
Alla workflows utom validate loggar in i AWS med __OIDC__ (tillfälliga nycklar, 2 timmar för deploy, destroy och resilienstester, 1 timme för verify) via `nordvik-github-deploy-role`. Environment `production` får bara köras från branch `main`. I GitHub finns bara tre variabler (`AWS_DEPLOY_ROLE_ARN`, `ALERT_EMAIL`, `ADMIN_CIDR`) och inga hemligheter. `.gitignore` håller `config/nordvik.env` och lokala verifieringsrapporter (med kontonummer) i `docs/` utanför repot – rapporterna i `docs/evidence/` är maskerade och incheckade med avsikt – och `.gitattributes` tvingar LF-radslut för script och mallar.
 
### *__Defense in depth__*
 
| Lager | Skydd |
|---|---|
| Kant | ALB som enda väg in · wp-admin bara från admin-nätet (403 annars) · känsliga filer ger 404 · ogiltiga headers släpps · valfri WAF |
| Nätverk | tre nivåer i privata och publika subnät · data-nivån har ingen väg till internet · NACL per nivå · flow logs över avvisad trafik |
| Instanser | kedjade security groups (källa = security group) · ingen publik IP, ingen SSH, inget nyckelpar · IMDSv2 · krypterad disk · härdad Apache/PHP · veckopatchning |
| Identitet | least privilege per roll · MFA och admin-nät för IT-drift · konsulten bara läsrätt · explicita Deny-regler (radering, region, CloudTrail, egen roll) · inga lagrade nycklar (instansroller, OIDC) |
| Data | kryptering i vila (RDS, EFS, S3, EBS) och under överföring (TLS krävs av RDS, EFS och S3) · hemligheter genereras av AWS · backup som inte kan raderas av servrarna (roll __och__ bucket policy) · versionshantering |
| Spårbarhet | CloudTrail i alla regioner med loggvalidering · central loggning · larm till driften |
 
### *__Kostnadsstyrning__*
 
#### *__Val i miljön som håller nere kostnaden__*
 
| Val | Effekt |
|---|---|
| t3.micro, t4g.micro (NAT) och db.t4g.micro | minsta lämpliga storlekar, Free Tier-berättigade (för RDS gäller Free Tier bara Single-AZ – Multi-AZ kostar extra men krävs för AZ-bortfall) |
| NAT-instans i stället för NAT Gateway | några USD i stället för cirka 35 USD/månad |
| S3 gateway endpoint | gratis, backup och paket går inte via NAT |
| Flow logs bara för `REJECT` | mindre loggvolym |
| Minimum 2 servrar, förvärmning bara vid månadsskiftet | betalar bara för extra kapacitet när den behövs |
| EFS Infrequent Access efter 30 dagar | billigare lagring för filer som sällan används |
| WAF och HTTPS valbara | slås på när Nordvik har en domän (WAF cirka 8–10 USD/månad) |
| Livscykelregler på backup och loggar | backuper raderas efter 30 dagar, loggar efter 30 dagar, CloudTrail efter 90 dagar |
 
#### *__Uppföljning av kostnaden__*
 
| Steg | Hur | Status i labbet |
|---|---|---|
| Budget med larm | `nordvik-monthly-budget`: mail vid 50 % och 80 % av 120 USD och om prognosen överstiger 100 % | finns, mailadressen verifierad, status Healthy |
| Uppskattning före drift | AWS Pricing Calculator för eu-north-1: 2 × t3.micro (4 under månadsskiftet), RDS db.t4g.micro Multi-AZ 20 GB, ALB, NAT-instans, EFS cirka 20 GB, S3 och CloudWatch | bör göras före driftsättning – labbets kostnad är inte representativ, eftersom miljön revs mellan testerna |
| Utvärdering efter en tids drift | se nedan | görs när miljön har körts dygnet runt i en till två månader |
 
#### *__Utvärdera och anpassa efter en tids drift__*
 
En uppskattning bygger på antaganden. Den verkliga kostnaden syns först när miljön har körts med riktiga hyresgäster, och då kan miljön anpassas efter faktisk användning:
 
- __Följ kostnaden per tjänst:__ aktivera taggen `Project=nordvik` som kostnadstagg (cost allocation tag) och följ kostnaden per tjänst och månad i AWS Cost Explorer. Då syns vad som kostar mest – till exempel RDS Multi-AZ, ALB eller datatrafik.
- __Jämför med mätvärdena:__ CloudWatch visar hur mycket CPU, minne och disk som faktiskt används och hur många servrar som körs över månaden. Ligger servrarna långt under CPU-målet även vid månadsskiftet kan förvärmningen sänkas. Ligger de ofta vid max behövs större instanser eller cache.
- __Låt AWS föreslå storlekar:__ AWS Compute Optimizer analyserar några veckors mätvärden och föreslår om instanserna är för stora eller för små. AWS Trusted Advisor pekar ut resurser som inte används.
- __Binda kostnaden när användningen är stabil:__ när storlekarna har satt sig kan Savings Plans eller reserverad kapacitet för RDS ge lägre pris mot ett åtagande på ett eller tre år – men inte förrän man vet vad som faktiskt behövs.
- __Upprepa:__ gå igenom kostnaden varje månad efter månadsskiftet, när toppen har passerat, och justera budgetens nivåer om behovet ändras.

### *__Dimensionering och löpande utvärdering__*
 
Miljön är dimensionerad efter förutsättningarna i verksamhetsunderlaget (2 600 besök/dag, 10–20 samtidiga, upp mot 120 vid månadsskiftet, cirka 2 GB databas och 20 GB filer) och efter lasttesterna i labbet. Det är uppskattningar. Lasttestet simulerar besökare med curl, medan riktiga hyresgäster loggar in, laddar upp filer och använder portalen på andra sätt och vid andra tider. Det riktiga testet blir när portalen är i drift, och därför bör miljön utvärderas löpande. Inte bara kostnaden utan också behovet av resurser.
 
| Antagande i dag | Följs upp med | Anpassas genom |
|---|---|---|
| En t3.micro klarar cirka 30 samtidiga besökare | CPU, minne och antal servrar på dashboarden, ALB:ns svarstider och 5xx-fel | `INSTANCE_TYPE`, `MIN_SIZE`, `MAX_SIZE` i `config/nordvik.env` |
| Toppen ligger den 25:e–2:a | när antalet servrar faktiskt ökar över månaden | `MONTH_END_MIN_SIZE`, tiderna för schemalagd skalning i mallen |
| CPU-mål 60 % och larm vid 70/80/80 % | hur ofta larmen går och om de leder till åtgärd | parametrarna i `V49_05-app.yaml` och `V49_06-monitoring.yaml` |
| db.t4g.micro räcker vid normal last | databasens CPU, minne och anslutningar, långsamma frågor i loggen | `DB_INSTANCE_CLASS`, sidcache eller Aurora (se Cloud native) |
| Databasen växer 100 MB/mån och filerna 500 MB/mån | `FreeStorageSpace` och EFS-storleken | databasens lagring i `V49_03-data.yaml`, EFS växer själv |
| Backup en gång per dygn räcker | hur mycket data som ändras per dag | backup-timerns schema |
 
__Arbetssätt:__ gå igenom mätvärden, larm och kostnad efter varje månadsskifte och samla underlaget i några månader innan större ändringar görs. Eftersom allt är IaC ändras ett värde i inställningarna eller mallen och rullas ut med `V49 deploy` – servrarna byts ut en i taget utan avbrott. Kostnadsdelen beskrivs under *Kostnadsstyrning*.
 
### *__Begränsningar och iakttagelser__*
 
| Område | Iakttagelse | Åtgärd / förslag |
|---|---|---|
| HTTPS | Portalen körs över HTTP ("Inte säker"), eftersom det inte finns någon egen domän i labbet | `CertificateArn` och `DomainName` finns som parametrar – med ett ACM-certifikat skapas HTTPS-lyssnaren och HTTP omdirigeras |
| Utgående trafik | NAT-instansen finns bara i public-a, och båda app-subnäten använder den. Om hela AZ a faller fortsätter servrarna i AZ b att svara besökare, men de når inte AWS-tjänster utan endpoint (Secrets Manager, Systems Manager, CloudWatch), och nya servrar kan inte byggas (WordPress, WP-CLI, Secrets Manager, cfn-signal). AZ-testet tog bort AZ:n ur Auto Scaling-gruppen men inte NAT-instansen | NAT Gateway per AZ (`NatType=Gateway`), VPC interface endpoints för Secrets Manager, SSM och CloudWatch, eller en färdig AMI |
| Databasen under extrem last | Under stresstestet (120 besökare utan paus) blev db.t4g.micro flaskhalsen: 0,9 % HTTP 500 och `alb-5xx-errors` gick | sidcache (till exempel CloudFront eller ett cache-tillägg), större databasklass eller Aurora |
| Uppstartstid | En ny server tar cirka 2–3 minuter att bygga och bli frisk, och minneslarmet kan slå till kortvarigt under uppstarten | färdig AMI ("golden image") med EC2 Image Builder, eller fler utvärderingsperioder |
| Minnesmätning | `mem_used_percent` räknar sidcache som ledig | larmet använder `mem_available_percent` |
| Larmgräns för databasens minne | Gränsen 200 MiB låg över normalnivån (cirka 170 MB) och larmet stod i ALARM från start | sänkt till 64 MiB. Lärdom: `aws cloudformation deploy` behåller en stacks gamla parametervärden, så gränsen skickas nu uttryckligen av deploy-scriptet |
| Dashboard | Två Metrics Insights-frågor i samma graf gav ett fel | en graf per fråga |
| Tidszoner | Rapporter och de flesta loggar använder UTC, larmhistoriken svensk tid (+01:00) | anges vid varje logg i verifieringen |
| TLS till databasen | Trafiken är krypterad, men WordPress verifierar inte databasens certifikat | installera RDS CA-paketet och verifiera certifikatet |
| RDS automatisk backup | 1 dag (max på Free plan) | 30 dagar uppfylls av S3-dumparna. 7 dagar eller mer på ett betalt konto |
| EFS | AWS Backup avstängt | med avsikt – filerna säkerhetskopieras till S3 |
| CloudTrail | Ingen KMS-kryptering och ingen koppling till CloudWatch Logs | valt bort för kostnaden. Kan slås på |
| GitHub | Required reviewers är inte påslaget för `production` – i labbet finns bara en person, som då skulle godkänna sina egna körningar. Environmenten är begränsad till `main` | i produktion: en annan person i IT-drift godkänner varje deploy och destroy, och administratörer får inte gå förbi regeln |
| IAM-grupper | Tomma i labbet | användare läggs till med `V49_create-iam-users.sh` när personerna börjar |
| Admin-nät | Labbet använder egen IP | `V49_set-admin-cidr.sh 198.51.100.0/24` vid överlämning |
| Kostnad i labbet | Miljön revs mellan testerna och var bara uppe några timmar åt gången, delvis inom Free Tier. Budgetens siffror för december säger därför inte vad drift dygnet runt kostar | kostnaden för kontinuerlig drift uppskattas med AWS Pricing Calculator och följs upp efter en tids drift (se Kostnadsstyrning) |

### *__Väg till Cloud native / Cloud native strategi__*
 
__Redan cloud native:__ IaC (CloudFormation i GitHub), hanterade tjänster (RDS, EFS, S3), Auto Scaling över två AZ, självläkning, serverless kontroller (Lambda) och roller i stället för nycklar. WordPress körs dock fortfarande på servrar som byggs, patchas och övervakas inifrån.
 
__Strategi:__ stegvis. Varje steg löser ett problem som setts i testerna, kan backas och prövas mot budgeten. Alla tjänster finns i eu-north-1, så data stannar i Sverige.
 
#### *__Steg och valda AWS-tjänster__*
 
1. __Säkrare kant:__ Route 53 + ACM ger HTTPS (parametrarna finns redan i mallen). AWS WAF stoppar skadliga anrop. CloudFront cachar statiskt innehåll och avlastar databasen, som var flaskhalsen i stresstestet – men bara publikt innehåll, eftersom CloudFront cachar utanför Sverige.
2. __Inga enskilda felpunkter:__ NAT Gateway per AZ eller VPC-endpoints för Secrets Manager, SSM och CloudWatch, eftersom NAT-instansen i dag bara finns i AZ a.
3. __Mindre serverunderhåll:__ EC2 Image Builder (färdig AMI, snabbare start än dagens 2–3 min), AWS Backup med Vault Lock (backuper som ingen kan radera) och IAM Identity Center (SSO med MFA för personalen).
4. __Containrar:__ WordPress på ECS med Fargate, image i ECR, bakom samma ALB och med samma EFS, RDS och Secrets Manager. Inga servrar att patcha och uppstart på sekunder.
   - __Inte Lambda:__ WordPress är en långlivad applikation som läser och skriver filer.
   - __Inte EKS:__ Kubernetes är för stort för en webbplats och en IT-drift på tre personer.
5. __Databasen vid behov:__ Aurora Serverless v2 skalar med månadsskiftet, ElastiCache minskar databasfrågorna.
 
__Genom alla steg:__ GuardDuty (hotdetektering), Security Hub/Config (kontroll mot best practice) och automatisk rotation av lösenord i Secrets Manager.
 
#### *__Vad det ger__*
 
- __Skalbarhet:__ containrar och Aurora följer lasten på sekunder.
- __Säkerhet:__ HTTPS, WAF, inga servrar att patcha, oföränderliga backuper.
- __Drift:__ IT-drift arbetar med applikationen i stället för med servrarna.
- __Kostnad:__ i Nordviks storlek är EC2 i Free Tier billigast i dag. Vinsten med Fargate och Aurora är främst driften och tillgängligheten, så varje steg prövas mot budgeten på 120 USD/månad.

### *__Krav och var de uppfylls__*
 
| Krav | Lösning | Verifierat |
|---|---|---|
| 2 600 besök/dag, 10–20 samtidiga, 120 vid månadsskiftet | ALB + Auto Scaling 2–6, target tracking 60 %, förvärmning till 4 den 25:e–2:a | lasttest: 120 besökare, 0,0 % fel · stress: 3 → 5 servrar |
| Tåla bortfall av en server | ELB-hälsokontroll, Auto Scaling ersätter, systemd startar om tjänster | självläkning: Apache åter efter 6 s, server ersatt efter 2 min 25 s, 100 % tillgänglighet |
| Tåla bortfall av en AZ | allt i 2 AZ, RDS Multi-AZ, EFS regional | AZ-test: 94 % tillgänglighet, databasen bytte AZ |
| Databas ~2 GB (+100 MB/mån) | RDS 20 GiB, autoskalning till 50 GiB | – |
| Filer ~20 GB (+500 MB/mån) | EFS (växer automatiskt, IA efter 30 dagar) | – |
| Backup 30 dagar utanför servrarna | S3 med livscykel, versionshantering, daglig timer, backup-kontroll | backup-test, `backup-stale` OK |
| IT-drift full administration | `nordvik-it-ops-admin` | verify (D2), policysimulering |
| Konsult bara läsrätt | `nordvik-consultant-readonly` | verify (D2) |
| Servrar läsa/skriva backup men inte radera, inga nycklar | `nordvik-web-role` + bucket policy | verify, simulering (`explicitDeny`), test på server |
| Databasen aldrig nåbar från internet | privat data-subnät utan route, db-sg, NACL, `PubliclyAccessible=false` | verify (D3) |
| Admin bara från 198.51.100.0/24 (egen IP i labbet) | parametern `AdminCidr` i ALB-regler och IAM, `V49_set-admin-cidr.sh` | verify (D3), `admin-exposed` OK |
| Larm CPU > 70 % 5 min, minne > 80 %, disk > 80 % | 3 larm till SNS | larmtest: alla tre gick till ALARM och OK, mail mottagna |
| Max 120 USD/månad med budget och larm | budget med larm vid 50 %, 80 % och prognos 100 % | budgeten finns med verifierad mailadress och status Healthy |
| All data i Sverige | eu-north-1, regionspärr för IT-drift och GitHub | verify (IaC) |
| Mindre serverunderhåll | veckopatchning, ny AMI vid varje deploy, Session Manager, hanterade tjänster (RDS, EFS) | State Manager: Success |
| Namngivning `nordvik-<syfte>` | alla resurser, bucket `nordvik-backup-03timnor-01` | – |
 
### *__VG-kriterier__*
 
| Kriterium | Hur |
|---|---|
| IAM i en komplex lösning mellan flera roller | 8 roller med en uppgift var (webbserver, NAT, flow logs, 2 Lambda, IT-drift, konsult, GitHub). Människor via grupper som bara får anta roller. Villkor (MFA, käll-IP, region, External ID). Explicita Deny som skyddsräcken. Rollpolicy och bucket policy som dubbla lås. OIDC i stället för nycklar |
| Huvudsakligen IaC, parametriserad och återskapbar | 9 mallar med parametrar och export/import mellan lager. Inga resurser skapas manuellt i konsolen. Miljön revs och byggdes om helt från repot två gånger, och verify gick igenom direkt efteråt |
| Defense in depth i väsentliga delar | se avsnittet Defense in depth: kant, nätverk, instanser, identitet, data och spårbarhet |
| Automatisera en väsentlig del | deploy, verify, resilienstester och destroy som script och GitHub Actions · validering vid varje push · självläkning (Auto Scaling, systemd, NAT-återställning) · automatisk backup, patchning och skalning · serverlösa kontroller |

### *__Mappstruktur__*

```text
AWS_MOV25/
├── .github/
│   └── workflows/
│       ├── V49_validate.yml        # lint av mallar och script vid varje push
│       ├── V49_deploy.yml          # bygger eller uppdaterar miljön (OIDC, ingen nyckel)
│       ├── V49_verify.yml          # kontrollerar miljön mot kraven
│       ├── V49_resilience.yml      # beteendetester: backup, larm, last, självläkning, AZ-bortfall
│       └── V49_destroy.yml         # river hela miljön
├── V49_Examination/
│   ├── config/
│   │   └── nordvik.env.example     # mall för inställningarna (nordvik.env ignoreras av git)
│   ├── docs/
│   │   └── evidence/               # loggar och rapporter från verifieringen
│   │       ├── alarm-history.txt
│   │       ├── alb-requests-per-server.txt
│   │       ├── asg-activity.txt
│   │       ├── backup-objects.txt
│   │       ├── github-runs.txt
│   │       ├── rds-events.txt
│   │       ├── resilience-2026-12-03-1344.md
│   │       └── verification-2026-12-03.md
│   ├── infra/                      # CloudFormation-mallar, en per stack
│   │   ├── V49_00-foundation.yaml  # SNS för driftlarm, CloudTrail
│   │   ├── V49_01-network.yaml     # VPC, subnät, NACL, NAT, S3-endpoint, flow logs
│   │   ├── V49_02-security.yaml    # security groups
│   │   ├── V49_03-data.yaml        # RDS, EFS, backup-bucket, hemligheter
│   │   ├── V49_04-iam.yaml         # roller, grupper, bucket policy
│   │   ├── V49_05-app.yaml         # ALB, launch template, Auto Scaling, patchning
│   │   ├── V49_06-monitoring.yaml  # larm, dashboard, Lambda-kontroller
│   │   ├── V49_07-github-oidc.yaml # GitHub Actions-roll via OIDC
│   │   └── V49_08-budget.yaml      # budget 120 USD (us-east-1)
│   ├── pictures/                   # arkitekturbild och skärmbilder från verifieringen
│   ├── scripts/
│   │   ├── V49_lib.sh              # gemensamma funktioner
│   │   ├── V49_deploy.sh           # driftsätter stackarna i rätt ordning
│   │   ├── V49_validate.sh         # cfn-lint, mallvalidering, shellcheck
│   │   ├── V49_verify.sh           # 39 kontroller mot kraven
│   │   ├── V49_resilience-test.sh  # kör alla beteendetester, skriver rapport
│   │   ├── V49_load-test.sh        # månadsskiftestopp och stresstest
│   │   ├── V49_alarm-test.sh       # utlöser CPU-, minnes- och disklarmen
│   │   ├── V49_self-healing-test.sh# kraschar Apache och slår ut en server
│   │   ├── V49_az-failure-test.sh  # simulerar bortfall av en AZ + DB-failover
│   │   ├── V49_backup-now.sh       # kör backupen direkt och kontrollerar S3
│   │   ├── V49_create-iam-users.sh # skapar användare i IT-drift- eller konsultgruppen
│   │   ├── V49_set-admin-cidr.sh   # byter admin-nätet (egen IP / 198.51.100.0/24)
│   │   └── V49_destroy.sh          # river miljön
│   └── readme.md                   # den här dokumentationen
├── .gitattributes                  # LF-radslut för script och mallar
├── .gitignore                      # håller nordvik.env och känsliga rapporter utanför repot
└── README.md                       # översikt över kursens alla veckor
```

### *__Arkitektur (miljön) ritning__*

![alt text](pictures/architecture.png)

## *__3. Verifiering__*

### *__Webbsida (via lastbalanseraren):__*

![alt text](pictures/website.png)

### *__Stackar (eu-north-1):__*

![alt text](pictures/stacks.png)

### *__Budget-stacken (us-east-1):__*

![alt text](pictures/stacks_budget.png)

### *__VPC (resource map):__*

![alt text](pictures/vpc.png)

### *__Security groups:__*

![alt text](pictures/security_groups.png)

### *__Security group - ALB:__*

![alt text](pictures/security_group_alb.png)

### *__Security group - webbservrar:__*

![alt text](pictures/security_group_web.png)

### *__Security group - databas:__*

![alt text](pictures/security_group_db.png)

### *__Security group - EFS:__*

![alt text](pictures/security_group_efs.png)

### *__Security group - NAT-instans:__*

![alt text](pictures/security_group_nat.png)

### *__Lastbalanserarens regler (wp-admin och känsliga filer):__*

![alt text](pictures/alb_rules.png)

### *__Databasen är inte publik:__*

![alt text](pictures/rds_not_public.png)

### *__Network ACL:er:__*

![alt text](pictures/nacl.png)

### *__Network ACL - datanivån (regler):__*

![alt text](pictures/nacl_data.png)

### *__Network ACL - datanivån (subnät):__*

![alt text](pictures/nacl_data_2.png)

### *__VPC flow logs (inställning):__*

![alt text](pictures/vpc_flow_log.png)

### *__VPC flow logs (avvisad trafik):__*

![alt text](pictures/vpc_flow_log_2.png)

### *__Anslutning till server (ingen publik IP, ingen SSH):__*

![alt text](pictures/ec2_security.png)

### *__Session Manager på webbserver:__*

![alt text](pictures/ssm.png)

### *__IAM-roller:__*

![alt text](pictures/iam_roles.png)

### *__Webbserverns roll:__*

![alt text](pictures/iam_roles_web.png)

### *__Webbserverns roll - simulering (får skriva, får inte radera):__*

![alt text](pictures/iam_roles_web_2.png)

### *__IT-driftens roll - trust policy (MFA och kontorsnät):__*

![alt text](pictures/iam_roles_ops.png)

### *__Användargrupper:__*

![alt text](pictures/user_groups.png)

### *__Backup-bucketens policy:__*

![alt text](pictures/iam_bucket_policy.png)

### *__Backuper i S3:__*

![alt text](pictures/backup_db.png)

### *__Livscykelregler (30 dagar):__*

![alt text](pictures/backup_db_lifecycle.png)

### *__Versionshantering:__*

![alt text](pictures/backup_db_versioning.png)

### *__EFS file system policy:__*

![alt text](pictures/efs_policy.png)

### *__Självläkning (Auto Scaling ersätter en osund server):__*

![alt text](pictures/asg_activity.png)

### *__Autoskalning vid hög CPU:__*

![alt text](pictures/asg_activity_2.png)

### *__Skalningspolicy och schemalagd skalning vid månadsskiftet:__*

![alt text](pictures/asg_automatic_scaling.png)

### *__Target group (friska servrar i två AZ):__*

![alt text](pictures/target_group.png)

### *__Fleet Manager (servrar hanterade av Systems Manager):__*

![alt text](pictures/fleet_manager.png)

### *__Automatisk patchning (State Manager):__*

![alt text](pictures/state_manager_patchning.png)

### *__Dashboard (testerna 12:30-16:30 UTC):__*

![alt text](pictures/dashboard.png)

### *__Alarm finns och fungerar:__*

![alt text](pictures/alarms.png)

De `TargetTracking-…-AlarmLow` som står i ALARM tillhör Auto Scaling-gruppens skalning, inte projektets larm. De står i ALARM när lasten är låg och gruppen redan är på minimum (2 servrar), och e-post skickas inte.

### *__Larm-mail (ALARM och OK):__*

![alt text](pictures/alarm_mail.png)

### *__Serverlösa kontroller (Lambda):__*

![alt text](pictures/lambda.png)

### *__Budget:__*

![alt text](pictures/budget.png)

### *__CloudTrail:__*

![alt text](pictures/trail.png)

### *__Lyckade workflow-körningar:__*

![alt text](pictures/workflow_runs.png)

### *__Validering (lint) OK:__*

![alt text](pictures/lint_ok.png)

### *__Environment production (endast main):__*

![alt text](pictures/github_environments.png)

### *__Inga hemligheter i GitHub:__*

![alt text](pictures/github_secrets.png)

### *__Variabler (inga AWS-nycklar, OIDC):__*

![alt text](pictures/github_variables.png)

### *__Miljön riven (destroy):__*

![alt text](pictures/destroy.png)

### *__Loggar och rapporter__*

Nedan återges filerna i `docs/evidence/` i textform. Rader som är längre än 110 tecken är radbrutna för att få plats i PDF:en (indraget = fortsättning på raden ovan). Originalfilerna i repot är oförändrade.

### *__Resiliens- och verifieringstest, alla tester (GitHub Actions, 2026-12-03):__*

*Fil: `docs/evidence/resilience-2026-12-03-1344.md`* - Körningen `V49 resilience tests` med testet *all* och databas-failover. Tider i UTC.

```text
# Resilience test report - Nordvik tenant portal

Run: 2026-12-03 13:44 UTC  |  Region: eu-north-1  |  Test: all --with-db-failover

| Area | Test | Result | Details |
|---|---|---|---|
| Backup | Database dump and file sync reached S3 | PASS | dump 21989 bytes, 0 min old; files 0 min old |
| Alarm | nordvik-web-memory-high | PASS | ALARM at 2026-12-03T13:47:14.278000+00:00, about 1 min after the
    stress started |
| Alarm | nordvik-web-disk-high | PASS | ALARM at 2026-12-03T13:47:13.652000+00:00, about 1 min after the
    stress started |
| Alarm | nordvik-web-cpu-high | PASS | ALARM at 2026-12-03T13:48:37.465000+00:00, about 3 min after the
    stress started |
| Alarm | memory stress on the server (own measurement) | INFO | 13:48:51 used(available) 89.7% used(agent)
    72.5% available 94 MB held 416 MB |
| Scaling | Month-end peak (120 visitors, think 5s): portal served them (< 5 % errors) | PASS | 12403
    requests, 0.0 % errors, avg 0.79s; servers 2 -> max 3 |
| Scaling | Stress (120 visitors without pause): Auto Scaling added servers | PASS | 3 -> max 5 servers; 0.9 %
    errors, avg 1.99s, codes: 200:42986 500:385 000:20  |
| Self-healing | Crashed Apache restarted automatically (systemd) | PASS | back after 6 s, target still
    healthy |
| Self-healing | ALB took the failing server out of service (<= 2 min) | PASS | i-02c6cdb78bad2be23 unhealthy
    after 44 s |
| Self-healing | Auto Scaling replaced the failing server (<= 15 min) | PASS | replacement i-07ee1d04ffee05bad
    healthy after 2 min 25 s |
| Self-healing | Portal answered during the failure (>= 95 %) | PASS | 100.00 % of 57 probes |
| Availability | Portal answered while eu-north-1a was lost (>= 90 %) | PASS | 94.12 % of 51 probes |
| Availability | Database failed over to the standby AZ | PASS | eu-north-1a -> eu-north-1b |
| Availability | Servers back in both AZs and healthy after the test | PASS | 2 AZs, 3 healthy targets |
| Verify | All configuration checks after the tests | PASS | see verification report |

**Summary:** all tests passed.
```

### *__Verifiering efter ombyggnad från grunden (GitHub Actions, 2026-12-03 12:02 UTC):__*

*Fil: `docs/evidence/verification-2026-12-03.md`* - Alla konfigurationskontroller från `V49_verify.sh` (39 st), inklusive kontrollerna på en webbserver, körda direkt efter att miljön rivits och byggts upp igen från koden. Tider i UTC.

```text
# Verification report - Nordvik tenant portal

Run: 2026-12-03 12:02 UTC  |  Region: eu-north-1  |  Account: (redacted)  |  Run by: GitHub Actions

| Part | Check | Result | Details |
|---|---|---|---|
| IaC | All CloudFormation stacks deployed | PASS | 8 stacks complete |
| IaC | Region is eu-north-1 (data in Sweden) | PASS | eu-north-1 |
| D1 Compute | Portal start page answers | PASS | HTTP 200 |
| D1 Compute | Health endpoint answers | PASS | HTTP 200 |
| D1 Compute | IMDSv2 required on web servers | PASS | HttpTokens: required required |
| D3 Network | wp-config.php is never served | PASS | HTTP 404 |
| D3 Network | wp-admin reachable from your IP (57.154.6.6/32) only if inside ADMIN_CIDR | PASS | HTTP 403 |
| D3 Network | Web servers have no public IP | PASS | public IPs: none |
| D3 Network | No SSH and no open ingress behind the ALB | PASS | no port 22 and no 0.0.0.0/0 ingress behind the ALB |
| D3 Network | Data tier has no route to the internet | PASS | default routes in data tier: 0 |
| D3 Network | Database is not publicly accessible | PASS | PubliclyAccessible=False |
| D4 Storage | Database storage encrypted | PASS | StorageEncrypted=True |
| D4 Storage | Database Multi-AZ matches DB_MULTI_AZ=true | PASS | MultiAZ=True |
| D4 Storage | Backup bucket private and versioned | PASS | nordvik-backup-03timnor-01 public-block=[True	True	True	True] versioning=Enabled |
| D4 Storage | Database dumps expire after 30 days | PASS | db dumps expire after 30 days |
| D6 Scaling | Web servers in at least two AZs | PASS | AZs: eu-north-1a eu-north-1b  |
| D6 Scaling | At least two healthy targets behind the ALB | PASS | healthy targets: 2 |
| D2 IAM | Web role may write backups | PASS | nordvik-web-role s3:PutObject -> allowed |
| D2 IAM | Web role may NOT delete backups | PASS | nordvik-web-role s3:DeleteObject -> explicitDeny |
| D2 IAM | Consultant may list instances | PASS | nordvik-consultant-readonly ec2:DescribeInstances -> allowed |
| D2 IAM | Consultant may read logs | PASS | nordvik-consultant-readonly logs:FilterLogEvents -> allowed |
| D2 IAM | Consultant may NOT read backup data | PASS | nordvik-consultant-readonly s3:GetObject -> explicitDeny |
| D2 IAM | Consultant may NOT stop instances | PASS | nordvik-consultant-readonly ec2:StopInstances -> implicitDeny |
| D2 IAM | IT operations may manage instances | PASS | nordvik-it-ops-admin ec2:StopInstances -> allowed |
| D7 Monitoring | Memory metric from CloudWatch agent | PASS | CWAgent/mem_available_percent series: 25 |
| D7 Monitoring | Disk metric from CloudWatch agent | PASS | CWAgent/disk_used_percent series: 61 |
| D7 Monitoring | Alarm nordvik-web-cpu-high exists | PASS | state OK |
| D7 Monitoring | Alarm nordvik-web-memory-high exists | PASS | state OK |
| D7 Monitoring | Alarm nordvik-web-disk-high exists | PASS | state OK |
| D7 Monitoring | Alarm nordvik-db-cpu-high exists | PASS | state OK |
| D7 Monitoring | Alarm nordvik-db-disk-high exists | PASS | state OK |
| D7 Monitoring | Alarm nordvik-portal-unavailable exists | PASS | state OK |
| D7 Monitoring | Alarm nordvik-backup-stale exists | PASS | state ALARM |
| D7 Monitoring | Alert e-mail subscription confirmed | PASS | unconfirmed subscriptions: 0 |
| Cost | Monthly budget with alerts | PASS | limit 120.0 USD |
| D2 IAM | No access keys on the server (instance role in use) | PASS | arn:aws:sts::************:assumed-role/nordvik-web-role/i-08627fbc6a5057247
	 |
| D4 Storage | EFS mounted on the server | PASS | /mnt/efs is a mountpoint
127.0.0.1:/     8.0E     0  8.0E   0% /mnt/efs
	 |
| D2 IAM | Server can write to the backup bucket | PASS | write-ok
	 |
| D2 IAM | Server can NOT delete from the backup bucket | PASS | delete-denied
	 |

**Summary:** 39 passed, 0 failed.
```

### *__Auto Scaling-aktivitet (skalning, AZ-bortfall och självläkning):__*

*Fil: `docs/evidence/asg-activity.txt`* - Senaste händelsen först. Tider i UTC (svensk tid = UTC+1).

```text
2026-12-03T14:47:53.275000+00:00  Successful  Terminating EC2 instance: i-0af260475b268b03e  At
    2026-12-03T14:47:39Z a monitor alarm
    TargetTracking-nordvik-web-asg-AlarmLow-67fe0d2e-e948-4fd3-aad5-524f6cea2024 in state ALARM triggered
    policy nordvik-app-CpuTargetTrackingPolicy-RcuSyoBfuBWN changing the desired capacity from 3 to 2.  At
    2026-12-03T14:47:53Z an instance was taken out of service in response to a difference between desired and
    actual capacity, shrinking the capacity from 3 to 2.  At 2026-12-03T14:47:53Z instance i-0af260475b268b03e
    was selected for termination.
2026-12-03T14:42:42.154000+00:00  Successful  Terminating EC2 instance: i-079c69611805d5cd5  At
    2026-12-03T14:42:29Z a monitor alarm
    TargetTracking-nordvik-web-asg-AlarmLow-67fe0d2e-e948-4fd3-aad5-524f6cea2024 in state ALARM triggered
    policy nordvik-app-CpuTargetTrackingPolicy-RcuSyoBfuBWN changing the desired capacity from 4 to 3.  At
    2026-12-03T14:42:41Z an instance was taken out of service in response to a difference between desired and
    actual capacity, shrinking the capacity from 4 to 3.  At 2026-12-03T14:42:42Z instance i-079c69611805d5cd5
    was selected for termination.
2026-12-03T14:37:20.715000+00:00  Successful  Terminating EC2 instance: i-07e933f0eceb449da  At
    2026-12-03T14:37:08Z a monitor alarm
    TargetTracking-nordvik-web-asg-AlarmLow-67fe0d2e-e948-4fd3-aad5-524f6cea2024 in state ALARM triggered
    policy nordvik-app-CpuTargetTrackingPolicy-RcuSyoBfuBWN changing the desired capacity from 5 to 4.  At
    2026-12-03T14:37:20Z an instance was taken out of service in response to a difference between desired and
    actual capacity, shrinking the capacity from 5 to 4.  At 2026-12-03T14:37:20Z instance i-07e933f0eceb449da
    was selected for termination.
2026-12-03T14:28:17.795000+00:00  Successful  Terminating EC2 instance: i-0f3f4845b3c3545b1  At
    2026-12-03T14:28:17Z an instance was taken out of service in response to a difference between desired and
    actual capacity, shrinking the capacity from 6 to 5.  At 2026-12-03T14:28:17Z instance i-0f3f4845b3c3545b1
    was selected for termination.
2026-12-03T14:28:06.853000+00:00  Successful  Terminating EC2 instance: i-04b6c2ec0d34342da  At
    2026-12-03T14:27:56Z instances were launched to balance instances in zones  eu-north-1b eu-north-1a with
    other zones resulting in more than desired number of instances in the group.  At 2026-12-03T14:28:06Z an
    instance was taken out of service in response to a difference between desired and actual capacity,
    shrinking the capacity from 7 to 6.  At 2026-12-03T14:28:06Z instance i-04b6c2ec0d34342da was selected for
    termination.
2026-12-03T14:27:57.832000+00:00  Successful  Launching a new EC2 instance: i-079c69611805d5cd5  At
    2026-12-03T14:27:48Z a user request added the zones eu-north-1a to this AutoScalingGroup and the group may
    require rebalancing.  At 2026-12-03T14:27:55Z availability zones  eu-north-1b eu-north-1a had  5 0
    instances respectively. An instance was launched to aid in balancing the group's zones.
2026-12-03T14:27:57.832000+00:00  Successful  Launching a new EC2 instance: i-09146fc07fb96a04a  At
    2026-12-03T14:27:48Z a user request added the zones eu-north-1a to this AutoScalingGroup and the group may
    require rebalancing.  At 2026-12-03T14:27:55Z availability zones  eu-north-1b eu-north-1a had  5 0
    instances respectively. An instance was launched to aid in balancing the group's zones.
2026-12-03T14:25:45.111000+00:00  Successful  Terminating EC2 instance: i-0f03cbfa962274629  At
    2026-12-03T14:25:34Z instances were launched to compensate for instances in  invalid availability zones
    eu-north-1a resulting in more than desired number of instances in the group.  At 2026-12-03T14:25:44Z an
    instance was taken out of service in response to a difference between desired and actual capacity,
    shrinking the capacity from 7 to 5.  At 2026-12-03T14:25:45Z instance i-0a7bddfe7c332dc3c was selected for
    termination.  At 2026-12-03T14:25:45Z instance i-0f03cbfa962274629 was selected for termination.
2026-12-03T14:25:45.037000+00:00  Successful  Terminating EC2 instance: i-0a7bddfe7c332dc3c  At
    2026-12-03T14:25:34Z instances were launched to compensate for instances in  invalid availability zones
    eu-north-1a resulting in more than desired number of instances in the group.  At 2026-12-03T14:25:44Z an
    instance was taken out of service in response to a difference between desired and actual capacity,
    shrinking the capacity from 7 to 5.  At 2026-12-03T14:25:45Z instance i-0a7bddfe7c332dc3c was selected for
    termination.  At 2026-12-03T14:25:45Z instance i-0f03cbfa962274629 was selected for termination.
2026-12-03T14:25:36.108000+00:00  Successful  Launching a new EC2 instance: i-0af260475b268b03e  At
    2026-12-03T14:25:34Z a user request removed the zones eu-north-1a from this AutoScalingGroup making them
    invalid.  At 2026-12-03T14:25:34Z invalid availability zones  eu-north-1a had  2 instances respectively.
    An instance was launched to aid in  migrating instances from these zones to valid ones.
2026-12-03T14:25:36.108000+00:00  Successful  Launching a new EC2 instance: i-07e933f0eceb449da  At
    2026-12-03T14:25:34Z a user request removed the zones eu-north-1a from this AutoScalingGroup making them
    invalid.  At 2026-12-03T14:25:34Z invalid availability zones  eu-north-1a had  2 instances respectively.
    An instance was launched to aid in  migrating instances from these zones to valid ones.
2026-12-03T14:23:34.425000+00:00  Successful  Launching a new EC2 instance: i-07ee1d04ffee05bad  At
    2026-12-03T14:23:32Z an instance was launched in response to an unhealthy instance needing to be replaced.
2026-12-03T14:23:32.589000+00:00  Successful  Terminating EC2 instance: i-02c6cdb78bad2be23  At
    2026-12-03T14:23:32Z an instance was taken out of service in response to an ELB system health check
    failure.
2026-12-03T14:08:32.749000+00:00  Successful  Launching a new EC2 instance: i-0a7bddfe7c332dc3c  At
    2026-12-03T14:08:23Z a monitor alarm
    TargetTracking-nordvik-web-asg-AlarmHigh-c6f85313-a73a-4b2b-9ec2-b6efc71d6569 in state ALARM triggered
    policy nordvik-app-CpuTargetTrackingPolicy-RcuSyoBfuBWN changing the desired capacity from 3 to 5.  At
    2026-12-03T14:08:30Z an instance was started in response to a difference between desired and actual
    capacity, increasing the capacity from 3 to 5.
2026-12-03T14:08:32.555000+00:00  Successful  Launching a new EC2 instance: i-04b6c2ec0d34342da  At
    2026-12-03T14:08:23Z a monitor alarm
    TargetTracking-nordvik-web-asg-AlarmHigh-c6f85313-a73a-4b2b-9ec2-b6efc71d6569 in state ALARM triggered
    policy nordvik-app-CpuTargetTrackingPolicy-RcuSyoBfuBWN changing the desired capacity from 3 to 5.  At
    2026-12-03T14:08:30Z an instance was started in response to a difference between desired and actual
    capacity, increasing the capacity from 3 to 5.
2026-12-03T13:57:31.407000+00:00  Successful  Launching a new EC2 instance: i-0f3f4845b3c3545b1  At
    2026-12-03T13:57:23Z a monitor alarm
    TargetTracking-nordvik-web-asg-AlarmHigh-c6f85313-a73a-4b2b-9ec2-b6efc71d6569 in state ALARM triggered
    policy nordvik-app-CpuTargetTrackingPolicy-RcuSyoBfuBWN changing the desired capacity from 2 to 3.  At
    2026-12-03T13:57:29Z an instance was started in response to a difference between desired and actual
    capacity, increasing the capacity from 2 to 3.
2026-12-03T13:40:28.147000+00:00  Successful  Terminating EC2 instance: i-01726ed7770e453f3  At
    2026-12-03T13:40:20Z a monitor alarm
    TargetTracking-nordvik-web-asg-AlarmLow-67fe0d2e-e948-4fd3-aad5-524f6cea2024 in state ALARM triggered
    policy nordvik-app-CpuTargetTrackingPolicy-RcuSyoBfuBWN changing the desired capacity from 3 to 2.  At
    2026-12-03T13:40:28Z an instance was taken out of service in response to a difference between desired and
    actual capacity, shrinking the capacity from 3 to 2.  At 2026-12-03T13:40:28Z instance i-01726ed7770e453f3
    was selected for termination.
2026-12-03T13:35:16.730000+00:00  Successful  Terminating EC2 instance: i-00f7dde704deac4b3  At
    2026-12-03T13:35:08Z a monitor alarm
    TargetTracking-nordvik-web-asg-AlarmLow-67fe0d2e-e948-4fd3-aad5-524f6cea2024 in state ALARM triggered
    policy nordvik-app-CpuTargetTrackingPolicy-RcuSyoBfuBWN changing the desired capacity from 4 to 3.  At
    2026-12-03T13:35:16Z an instance was taken out of service in response to a difference between desired and
    actual capacity, shrinking the capacity from 4 to 3.  At 2026-12-03T13:35:16Z instance i-00f7dde704deac4b3
    was selected for termination.
2026-12-03T13:29:25.323000+00:00  Successful  Terminating EC2 instance: i-0c85160963d08477a  At
    2026-12-03T13:29:15Z a monitor alarm
    TargetTracking-nordvik-web-asg-AlarmLow-67fe0d2e-e948-4fd3-aad5-524f6cea2024 in state ALARM triggered
    policy nordvik-app-CpuTargetTrackingPolicy-RcuSyoBfuBWN changing the desired capacity from 5 to 4.  At
    2026-12-03T13:29:24Z an instance was taken out of service in response to a difference between desired and
    actual capacity, shrinking the capacity from 5 to 4.  At 2026-12-03T13:29:25Z instance i-0c85160963d08477a
    was selected for termination.
2026-12-03T13:24:23.772000+00:00  Successful  Terminating EC2 instance: i-0e62330c430274327  At
    2026-12-03T13:24:15Z a monitor alarm
    TargetTracking-nordvik-web-asg-AlarmLow-67fe0d2e-e948-4fd3-aad5-524f6cea2024 in state ALARM triggered
    policy nordvik-app-CpuTargetTrackingPolicy-RcuSyoBfuBWN changing the desired capacity from 6 to 5.  At
    2026-12-03T13:24:23Z an instance was taken out of service in response to a difference between desired and
    actual capacity, shrinking the capacity from 6 to 5.  At 2026-12-03T13:24:23Z instance i-0e62330c430274327
    was selected for termination.
2026-12-03T13:18:42.116000+00:00  Successful  Terminating EC2 instance: i-0070b8e7f59e6324b  At
    2026-12-03T13:18:31Z instances were launched to balance instances in zones  eu-north-1b eu-north-1a with
    other zones resulting in more than desired number of instances in the group.  At 2026-12-03T13:18:42Z an
    instance was taken out of service in response to a difference between desired and actual capacity,
    shrinking the capacity from 7 to 6.  At 2026-12-03T13:18:42Z instance i-0070b8e7f59e6324b was selected for
    termination.
2026-12-03T13:18:33.217000+00:00  Successful  Launching a new EC2 instance: i-00f7dde704deac4b3  At
    2026-12-03T13:18:31Z availability zones  eu-north-1b eu-north-1a had  4 2 instances respectively. An
    instance was launched to aid in balancing the group's zones.
2026-12-03T13:18:20.683000+00:00  Successful  Terminating EC2 instance: i-08627fbc6a5057247  At
    2026-12-03T13:18:09Z instances were launched to balance instances in zones  eu-north-1b eu-north-1a with
    other zones resulting in more than desired number of instances in the group.  At 2026-12-03T13:18:20Z an
    instance was taken out of service in response to a difference between desired and actual capacity,
    shrinking the capacity from 7 to 6.  At 2026-12-03T13:18:20Z instance i-08627fbc6a5057247 was selected for
    termination.
2026-12-03T13:18:11.660000+00:00  Successful  Launching a new EC2 instance: i-0f03cbfa962274629  At
    2026-12-03T13:18:09Z availability zones  eu-north-1b eu-north-1a had  5 1 instances respectively. An
    instance was launched to aid in balancing the group's zones.
2026-12-03T13:17:59.278000+00:00  Successful  Terminating EC2 instance: i-0c30cf24d0b024e39  At
    2026-12-03T13:17:48Z instances were launched to balance instances in zones  eu-north-1b eu-north-1a with
    other zones resulting in more than desired number of instances in the group.  At 2026-12-03T13:17:58Z an
    instance was taken out of service in response to a difference between desired and actual capacity,
    shrinking the capacity from 7 to 6.  At 2026-12-03T13:17:59Z instance i-0c30cf24d0b024e39 was selected for
    termination.
2026-12-03T13:17:50.373000+00:00  Successful  Launching a new EC2 instance: i-0e62330c430274327  At
    2026-12-03T13:17:38Z a user request added the zones eu-north-1a to this AutoScalingGroup and the group may
    require rebalancing.  At 2026-12-03T13:17:48Z availability zones  eu-north-1b eu-north-1a had  6 0
    instances respectively. An instance was launched to aid in balancing the group's zones.
2026-12-03T13:12:06.692000+00:00  Successful  Terminating EC2 instance: i-04042f4717aec87ff  At
    2026-12-03T13:11:56Z instances were launched to compensate for instances in  invalid availability zones
    eu-north-1a resulting in more than desired number of instances in the group.  At 2026-12-03T13:12:06Z an
    instance was taken out of service in response to a difference between desired and actual capacity,
    shrinking the capacity from 7 to 6.  At 2026-12-03T13:12:06Z instance i-04042f4717aec87ff was selected for
    termination.
2026-12-03T13:11:57.663000+00:00  Successful  Launching a new EC2 instance: i-02c6cdb78bad2be23  At
    2026-12-03T13:11:55Z invalid availability zones  eu-north-1a had  1 instances respectively. An instance
    was launched to aid in  migrating instances from these zones to valid ones.
2026-12-03T13:11:45.352000+00:00  Successful  Terminating EC2 instance: i-0be710349a64aa88d  At
    2026-12-03T13:11:34Z instances were launched to compensate for instances in  invalid availability zones
    eu-north-1a resulting in more than desired number of instances in the group.  At 2026-12-03T13:11:45Z an
    instance was taken out of service in response to a difference between desired and actual capacity,
    shrinking the capacity from 7 to 6.  At 2026-12-03T13:11:45Z instance i-0be710349a64aa88d was selected for
    termination.
2026-12-03T13:11:36.238000+00:00  Successful  Launching a new EC2 instance: i-0c30cf24d0b024e39  At
    2026-12-03T13:11:34Z invalid availability zones  eu-north-1a had  2 instances respectively. An instance
    was launched to aid in  migrating instances from these zones to valid ones.
2026-12-03T13:11:23.920000+00:00  Successful  Terminating EC2 instance: i-0f7ddbed2be29e20f  At
    2026-12-03T13:11:12Z instances were launched to compensate for instances in  invalid availability zones
    eu-north-1a resulting in more than desired number of instances in the group.  At 2026-12-03T13:11:23Z an
    instance was taken out of service in response to a difference between desired and actual capacity,
    shrinking the capacity from 7 to 6.  At 2026-12-03T13:11:23Z instance i-0f7ddbed2be29e20f was selected for
    termination.
2026-12-03T13:11:14.821000+00:00  Successful  Launching a new EC2 instance: i-01726ed7770e453f3  At
    2026-12-03T13:11:00Z a user request removed the zones eu-north-1a from this AutoScalingGroup making them
    invalid.  At 2026-12-03T13:11:12Z invalid availability zones  eu-north-1a had  3 instances respectively.
    An instance was launched to aid in  migrating instances from these zones to valid ones.
2026-12-03T13:03:33.463000+00:00  Successful  Launching a new EC2 instance: i-0c85160963d08477a  At
    2026-12-03T13:03:23Z a monitor alarm
    TargetTracking-nordvik-web-asg-AlarmHigh-c6f85313-a73a-4b2b-9ec2-b6efc71d6569 in state ALARM triggered
    policy nordvik-app-CpuTargetTrackingPolicy-RcuSyoBfuBWN changing the desired capacity from 5 to 6.  At
    2026-12-03T13:03:31Z an instance was started in response to a difference between desired and actual
    capacity, increasing the capacity from 5 to 6.
2026-12-03T12:57:32.127000+00:00  Successful  Launching a new EC2 instance: i-0070b8e7f59e6324b  At
    2026-12-03T12:57:23Z a monitor alarm
    TargetTracking-nordvik-web-asg-AlarmHigh-c6f85313-a73a-4b2b-9ec2-b6efc71d6569 in state ALARM triggered
    policy nordvik-app-CpuTargetTrackingPolicy-RcuSyoBfuBWN changing the desired capacity from 3 to 5.  At
    2026-12-03T12:57:30Z an instance was started in response to a difference between desired and actual
    capacity, increasing the capacity from 3 to 5.
2026-12-03T12:57:32.060000+00:00  Successful  Launching a new EC2 instance: i-04042f4717aec87ff  At
    2026-12-03T12:57:23Z a monitor alarm
    TargetTracking-nordvik-web-asg-AlarmHigh-c6f85313-a73a-4b2b-9ec2-b6efc71d6569 in state ALARM triggered
    policy nordvik-app-CpuTargetTrackingPolicy-RcuSyoBfuBWN changing the desired capacity from 3 to 5.  At
    2026-12-03T12:57:30Z an instance was started in response to a difference between desired and actual
    capacity, increasing the capacity from 3 to 5.
2026-12-03T12:46:30.500000+00:00  Successful  Launching a new EC2 instance: i-0f7ddbed2be29e20f  At
    2026-12-03T12:46:23Z a monitor alarm
    TargetTracking-nordvik-web-asg-AlarmHigh-c6f85313-a73a-4b2b-9ec2-b6efc71d6569 in state ALARM triggered
    policy nordvik-app-CpuTargetTrackingPolicy-RcuSyoBfuBWN changing the desired capacity from 2 to 3.  At
    2026-12-03T12:46:28Z an instance was started in response to a difference between desired and actual
    capacity, increasing the capacity from 2 to 3.
2026-12-03T11:53:07.151000+00:00  Successful  Launching a new EC2 instance: i-0be710349a64aa88d  At
    2026-12-03T11:52:55Z a user request update of AutoScalingGroup constraints to min: 2, max: 6, desired: 2
    changing the desired capacity from 0 to 2.  At 2026-12-03T11:53:05Z an instance was started in response to
    a difference between desired and actual capacity, increasing the capacity from 0 to 2.
2026-12-03T11:53:07.092000+00:00  Successful  Launching a new EC2 instance: i-08627fbc6a5057247  At
    2026-12-03T11:52:55Z a user request update of AutoScalingGroup constraints to min: 2, max: 6, desired: 2
    changing the desired capacity from 0 to 2.  At 2026-12-03T11:53:05Z an instance was started in response to
    a difference between desired and actual capacity, increasing the capacity from 0 to 2.
```

### *__Larmhistorik:__*

*Fil: `docs/evidence/alarm-history.txt`* - Tider i svensk tid (+01:00). Historiken omfattar alla testkörningar sedan 1 december; testerna i rapporten ovan motsvarar raderna från 3 december.

```text
2026-12-03T15:19:37.466000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-03T15:06:37.467000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-03T15:04:37.466000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-03T14:48:37.465000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-03T14:08:37.467000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-03T13:55:37.466000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-03T13:53:37.468000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-03T13:37:37.467000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-03T12:55:37.468000+01:00  nordvik-web-cpu-high  Alarm updated from INSUFFICIENT_DATA to OK
2026-12-02T19:33:48.364000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-02T19:16:48.363000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-02T19:14:48.366000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-02T18:58:48.365000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-02T16:48:48.365000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-02T16:32:48.366000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-02T16:09:48.370000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-02T15:54:48.367000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-02T15:53:48.364000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-02T15:38:48.365000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-02T15:13:48.366000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-02T14:57:48.365000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-02T14:32:48.366000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-02T14:26:48.364000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-02T14:01:48.365000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-02T13:45:48.366000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-02T13:25:48.366000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-02T13:09:48.366000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-02T12:50:48.365000+01:00  nordvik-web-cpu-high  Alarm updated from INSUFFICIENT_DATA to OK
2026-12-01T21:15:41.068000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-01T20:59:41.067000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-01T20:39:41.067000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-01T20:23:41.067000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-01T19:41:41.067000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-01T19:26:41.070000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-01T18:04:41.066000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-01T17:49:41.066000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-01T17:11:41.067000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-01T17:06:41.111000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-01T16:56:41.066000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-01T16:48:41.067000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-01T16:46:41.067000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-01T16:17:41.066000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-01T15:46:41.068000+01:00  nordvik-web-cpu-high  Alarm updated from ALARM to OK
2026-12-01T15:29:41.066000+01:00  nordvik-web-cpu-high  Alarm updated from OK to ALARM
2026-12-01T14:36:41.065000+01:00  nordvik-web-cpu-high  Alarm updated from INSUFFICIENT_DATA to OK
2026-12-03T15:32:14.283000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-03T15:29:14.272000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-03T15:16:14.275000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-03T15:12:14.267000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-03T15:05:14.271000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-03T14:47:14.278000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-03T14:25:14.269000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-03T14:21:14.270000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-03T14:19:14.271000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-03T14:14:14.265000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-03T14:11:14.268000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-03T14:07:14.268000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-03T14:05:14.265000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-03T14:01:14.270000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-03T13:52:14.266000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-03T13:37:14.272000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-03T12:56:14.265000+01:00  nordvik-web-memory-high  Alarm updated from INSUFFICIENT_DATA to OK
2026-12-02T19:47:25.490000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-02T19:43:25.492000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-02T19:41:25.490000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-02T19:37:25.490000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-02T19:26:25.486000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-02T19:21:25.486000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-02T19:15:25.495000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-02T18:57:25.494000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-02T17:06:25.486000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-02T17:01:25.497000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-02T16:48:25.497000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-02T16:37:25.491000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-02T16:14:25.490000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-02T16:12:29.874000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-02T16:09:29.375000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-02T15:37:29.372000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-02T15:16:54.176000+01:00  nordvik-web-memory-high  Alarm updated from ALARM to OK
2026-12-02T15:15:42.161000+01:00  nordvik-web-memory-high  Alarm updated from OK to ALARM
2026-12-02T12:49:47.979000+01:00  nordvik-web-memory-high  Alarm updated from INSUFFICIENT_DATA to OK
2026-12-01T14:36:14.906000+01:00  nordvik-web-memory-high  Alarm updated from INSUFFICIENT_DATA to OK
2026-12-03T15:06:13.648000+01:00  nordvik-web-disk-high  Alarm updated from ALARM to OK
2026-12-03T14:47:13.652000+01:00  nordvik-web-disk-high  Alarm updated from OK to ALARM
2026-12-03T13:55:13.655000+01:00  nordvik-web-disk-high  Alarm updated from ALARM to OK
2026-12-03T13:37:13.650000+01:00  nordvik-web-disk-high  Alarm updated from OK to ALARM
2026-12-03T12:56:13.644000+01:00  nordvik-web-disk-high  Alarm updated from INSUFFICIENT_DATA to OK
2026-12-02T19:16:34.028000+01:00  nordvik-web-disk-high  Alarm updated from ALARM to OK
2026-12-02T18:57:34.029000+01:00  nordvik-web-disk-high  Alarm updated from OK to ALARM
2026-12-02T16:12:34.034000+01:00  nordvik-web-disk-high  Alarm updated from ALARM to OK
2026-12-02T15:37:34.030000+01:00  nordvik-web-disk-high  Alarm updated from OK to ALARM
2026-12-02T15:15:34.031000+01:00  nordvik-web-disk-high  Alarm updated from ALARM to OK
2026-12-02T14:57:34.040000+01:00  nordvik-web-disk-high  Alarm updated from OK to ALARM
2026-12-02T14:31:34.025000+01:00  nordvik-web-disk-high  Alarm updated from ALARM to OK
2026-12-02T14:25:34.029000+01:00  nordvik-web-disk-high  Alarm updated from OK to ALARM
2026-12-02T13:27:34.035000+01:00  nordvik-web-disk-high  Alarm updated from ALARM to OK
2026-12-02T13:08:34.029000+01:00  nordvik-web-disk-high  Alarm updated from OK to ALARM
2026-12-02T12:50:34.032000+01:00  nordvik-web-disk-high  Alarm updated from INSUFFICIENT_DATA to OK
2026-12-01T20:41:57.468000+01:00  nordvik-web-disk-high  Alarm updated from ALARM to OK
2026-12-01T20:23:57.459000+01:00  nordvik-web-disk-high  Alarm updated from OK to ALARM
2026-12-01T19:44:57.457000+01:00  nordvik-web-disk-high  Alarm updated from ALARM to OK
2026-12-01T19:25:57.456000+01:00  nordvik-web-disk-high  Alarm updated from OK to ALARM
2026-12-01T18:07:57.467000+01:00  nordvik-web-disk-high  Alarm updated from ALARM to OK
2026-12-01T17:48:57.455000+01:00  nordvik-web-disk-high  Alarm updated from OK to ALARM
2026-12-01T15:48:56.560000+01:00  nordvik-web-disk-high  Alarm updated from ALARM to OK
2026-12-01T15:29:56.562000+01:00  nordvik-web-disk-high  Alarm updated from OK to ALARM
2026-12-01T14:36:56.560000+01:00  nordvik-web-disk-high  Alarm updated from INSUFFICIENT_DATA to OK
```

### *__RDS-händelser (Multi-AZ och failover):__*

*Fil: `docs/evidence/rds-events.txt`* - Tider i UTC.

```text
2026-12-02T15:48:19.864000+00:00  Multi-AZ instance failover started. 
2026-12-02T15:48:31.726000+00:00  DB instance restarted
2026-12-02T15:49:04.549000+00:00  The user requested a failover of the DB instance.
2026-12-02T15:49:04.549000+00:00  Multi-AZ instance failover completed
2026-12-02T18:32:46.146000+00:00  Multi-AZ instance failover started. 
2026-12-02T18:32:58.229000+00:00  DB instance restarted
2026-12-02T18:33:31.054000+00:00  The user requested a failover of the DB instance.
2026-12-02T18:33:31.054000+00:00  Multi-AZ instance failover completed
2026-12-02T19:15:17.613000+00:00  DB instance shutdown
2026-12-02T19:22:16.594000+00:00  DB instance deleted
2026-12-03T11:32:54.308000+00:00  DB instance restarted
2026-12-03T11:34:18.351000+00:00  DB instance created
2026-12-03T11:34:22.979000+00:00  DB instance shutdown
2026-12-03T11:34:33.857000+00:00  DB instance restarted
2026-12-03T11:35:13.746000+00:00  CloudWatch Logs Export enabled for logs [error, slowquery]
2026-12-03T11:36:14.771000+00:00  Applying modification to convert to a Multi-AZ DB Instance
2026-12-03T11:42:56.813000+00:00  Finished applying modification to convert to a Multi-AZ DB Instance
2026-12-03T11:44:09.771000+00:00  Backing up DB instance
2026-12-03T11:46:42.219000+00:00  Finished DB Instance backup
2026-12-03T13:11:07.703000+00:00  Multi-AZ instance failover started. 
2026-12-03T13:11:20.311000+00:00  DB instance restarted
2026-12-03T13:11:51.605000+00:00  Multi-AZ instance failover completed
2026-12-03T13:11:51.606000+00:00  The user requested a failover of the DB instance.
2026-12-03T14:25:47.244000+00:00  Multi-AZ instance failover started. 
2026-12-03T14:26:00.425000+00:00  DB instance restarted
2026-12-03T14:26:22.146000+00:00  Multi-AZ instance failover completed
2026-12-03T14:26:22.146000+00:00  The user requested a failover of the DB instance.
```

### *__Förfrågningar per server (lastbalansering):__*

*Fil: `docs/evidence/alb-requests-per-server.txt`*

```text
instance  i-0be710349a64aa88d
requests  17330
instance  i-02c6cdb78bad2be23
requests  17062
instance  i-0f03cbfa962274629
requests  16264
instance  i-08627fbc6a5057247
requests  15941
instance  i-0f3f4845b3c3545b1
requests  12983
instance  i-0f7ddbed2be29e20f
requests  12026
instance  i-0a7bddfe7c332dc3c
requests  4909
instance  i-0070b8e7f59e6324b
requests  4790
instance  i-04b6c2ec0d34342da
requests  4693
instance  i-04042f4717aec87ff
requests  4508
instance  i-0c85160963d08477a
requests  102
instance  i-07ee1d04ffee05bad
requests  23
instance  i-01726ed7770e453f3
requests  19
instance  i-0c30cf24d0b024e39
requests  17
instance  i-09146fc07fb96a04a
requests  8
instance  i-07e933f0eceb449da
requests  5
instance  i-0af260475b268b03e
requests  5
instance  i-079c69611805d5cd5
requests  2
instance  i-00f7dde704deac4b3
requests  2
instance  i-0e62330c430274327
requests  1
```

### *__Backuper i S3 (lista över objekten):__*

*Fil: `docs/evidence/backup-objects.txt`*

```text
2026-12-03 13:34:24   21.5 KiB db/2026-12-03/wordpress-20261203T123422Z.sql.gz
2026-12-03 14:45:09   21.5 KiB db/2026-12-03/wordpress-20261203T134507Z.sql.gz
```

### *__Lyckade GitHub Actions-körningar:__*

*Fil: `docs/evidence/github-runs.txt`* - Tider i UTC.

```text
2026-12-03T17:41  V49 deploy  (workflow_dispatch)  V49 deploy
2026-12-03T17:39  V49 validate  (push)  pass DB memory threshold explicitly (cloudformation deploy keeps old …
2026-12-03T17:17  V49 deploy  (workflow_dispatch)  V49 deploy
2026-12-03T17:16  V49 validate  (push)  verifications
2026-12-03T17:15  V49 validate  (push)  V49: split memory/disk dashboard widget, tune DB memory alarm to 64
    MiB
2026-12-03T13:43  V49 resilience tests  (workflow_dispatch)  V49 resilience tests
2026-12-03T13:28  V49 validate  (push)  V49: tests only use healthy servers; self-healing test
2026-12-03T12:02  V49 verify  (workflow_dispatch)  V49 verify
2026-12-02T19:09  V49 destroy  (workflow_dispatch)  V49 destroy
2026-12-02T17:53  V49 resilience tests  (workflow_dispatch)  V49 resilience tests
2026-12-02T17:51  V49 validate  (push)  alarm test starts from a clean state
2026-12-02T14:34  V49 resilience tests  (workflow_dispatch)  V49 resilience tests
2026-12-02T14:23  V49 deploy  (workflow_dispatch)  V49 deploy
2026-12-02T14:20  V49 validate  (push)  memory alarm on mem_available_percent (kernel view)
2026-12-02T13:53  V49 resilience tests  (workflow_dispatch)  V49 resilience tests
2026-12-02T13:51  V49 validate  (push)  alarm test no longer exits early when an alarm does not fire
2026-12-02T13:18  V49 validate  (push)  memory test logs both formulas, report includes server log
2026-12-02T12:02  V49 deploy  (workflow_dispatch)  V49 deploy
2026-12-02T11:59  V49 verify  (workflow_dispatch)  V49 verify
2026-12-01T20:58  V49 destroy  (workflow_dispatch)  V49 destroy
2026-12-01T20:56  V49 validate  (push)  adaptive memory stress in its own systemd unit
2026-12-01T19:17  V49 validate  (push)  latest resilience test scripts (memory test without swap)
2026-12-01T18:11  V49 validate  (push)  alarm test watches all alarms in parallel via alarm history
2026-12-01T17:11  V49 validate  (push)  fix
2026-12-01T16:35  V49 deploy  (workflow_dispatch)  V49 deploy
2026-12-01T16:25  V49 validate  (push)  reliable memory/disk alarms, hardened PHP-FPM, realistic load test
2026-12-01T14:25  V49 validate  (push)  V49: make resilience test executable
2026-12-01T14:24  V49 validate  (push)  call scripts via bash, safe summary steps
2026-12-01T14:18  V49 validate  (push)  shellcheck fixes in test scripts
2026-12-01T14:07  V49 verify  (workflow_dispatch)  V49 verify
2026-12-01T13:53  V49 validate  (push)  under construction front page, keep site out of search engines
2026-12-01T13:27  V49 validate  (push)  consistent PHP-FPM pool settings, service logs on failure
2026-12-01T13:07  V49 validate  (push)  install WordPress from tarball (no PHP zip extension on AL2023)
2026-12-01T12:52  V49 validate  (push)  EFS root access for bootstrap, upload bootstrap log on failure
2026-12-01T12:17  V49 validate  (push)  RDS backup retention 1 day (Free plan)
2026-12-01T12:05  V49 validate  (push)  MariaDB 11 parameter names, clean leftover backup bucket
2026-12-01T11:50  V49 validate  (push)  free Tier eligible NAT instance, auto-clean failed stacks
2026-12-01T11:33  V49 validate  (push)  trust GitHub immutable-ID OIDC subject
2026-11-30T13:36  V49 validate  (push)  new workflows added
2026-11-30T13:21  V49 validate  (push)  script and template fixes
```

> *__OBS – miljön byggd och testad igen efter ändringarna.__*
> Under verifieringen gjordes tre små ändringar, som alla gäller övervakningen:
>
> - Dashboardens widget för minne och disk delades upp i två, eftersom en graf bara kan innehålla en Metrics Insights-fråga (`V49_06-monitoring.yaml`).
> - Gränsen för larmet `nordvik-db-memory-high` sänktes från 200 MiB till 64 MiB, eftersom den gamla gränsen låg över databasens normala nivå (cirka 170 MB ledigt minne på en db.t4g.micro). Larmet stod därför i ALARM från start (`V49_06-monitoring.yaml`).
> - `V49_deploy.sh` skickar nu gränsen uttryckligen till stacken, eftersom `aws cloudformation deploy` behåller en befintlig stacks tidigare parametervärden. En ändrad standardparameter i mallen når annars aldrig fram.
>
> För att visa att ändringarna inte påverkar något annat revs miljön och byggdes upp igen från grunden med den slutliga koden. Lastbalanseraren fick därför en ny adress. Därefter kördes hela verifieringen och hela resilienstestet (backup, larm, månadsskiftestopp, stresstest, självläkning, AZ-bortfall och databas-failover), och alla tester gick igenom.

![alt text](pictures/after_changes_2.png)

![alt text](pictures/after_changes_1.png)

![alt text](pictures/after_changes_3.png)