data "aws_vpc" "selected" {
  id = var.vpc_id
}

data "aws_subnet" "selected_subnets" {
  for_each = toset(var.subnet_ids)
  id       = each.value
}

########################################
# Security Groups
########################################
resource "aws_security_group" "alb_sg" {
  name        = "alb-sg"
  description = "Allow HTTP from internet"
  vpc_id      = data.aws_vpc.selected.id

  ingress {
    from_port   = 80
    to_port     = 80
    protocol    = "tcp"
    cidr_blocks = ["0.0.0.0/0"]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "alb-sg"
  }
}

resource "aws_security_group" "instance_sg" {
  name        = "instance-sg"
  description = "Allow port 5000 from ALB"
  vpc_id      = data.aws_vpc.selected.id

  ingress {
    from_port       = 5000
    to_port         = 5000
    protocol        = "tcp"
    security_groups = [aws_security_group.alb_sg.id]
  }

  egress {
    from_port   = 0
    to_port     = 0
    protocol    = "-1"
    cidr_blocks = ["0.0.0.0/0"]
  }

  tags = {
    Name = "instance-sg"
  }
}

########################################
# Launch Template (Docker + Compose + docker-compose.yml)
########################################
resource "aws_launch_template" "app_lt" {
  name_prefix   = "app-lt-"
  image_id      = var.ami_id
  instance_type = var.instance_type
  key_name      = var.key_name

  vpc_security_group_ids = [aws_security_group.instance_sg.id]

  user_data = base64encode(<<-EOT
    #!/bin/bash
    set -eux

    yum update -y
    amazon-linux-extras install docker -y || yum install -y docker
    systemctl enable docker
    systemctl start docker
    usermod -a -G docker ec2-user

    mkdir -p /usr/lib/docker/cli-plugins
    curl -SL "https://github.com/docker/compose/releases/latest/download/docker-compose-linux-$(uname -m)"       -o /usr/lib/docker/cli-plugins/docker-compose
    chmod +x /usr/lib/docker/cli-plugins/docker-compose
    version: '3.8'
    services:
      db:
        image: mysql:8.0
        container_name: mysql-db
        restart: always
        environment:
          MYSQL_ROOT_PASSWORD: rootpass
          MYSQL_DATABASE: blogdb
          MYSQL_USER: bloguser
          MYSQL_PASSWORD: blogpass
        ports:
          - "3306:3306"

      web:
        image: rohithubstore/flask-image
        restart: always
        depends_on:
          - db
        environment:
          DATABASE_URL: "mysql+pymysql://bloguser:blogpass@db:3306/blogdb"
        ports:
          - "5000:5000"
    COMPOSE
    cd /home/ec2-user

    docker compose pull
    docker compose up -d
  EOT
  )

  tag_specifications {
    resource_type = "instance"
    tags = {
      Name = "terr-image"
    }
  }
}

########################################
# Target Group (port 5000, health check "/")
########################################
resource "aws_lb_target_group" "app_tg" {
  name        = "app-tg"
  port        = 5000
  protocol    = "HTTP"
  vpc_id      = data.aws_vpc.selected.id
  target_type = "instance"

  health_check {
    path                = "/"
    protocol            = "HTTP"
    matcher             = "200"
    interval            = 30
    timeout             = 5
    healthy_threshold   = 2
    unhealthy_threshold = 2
  }

  tags = {
    Name = "app-tg"
  }
}

########################################
# Application Load Balancer + Listener
########################################
resource "aws_lb" "app_alb" {
  name               = "app-alb"
  internal           = false
  load_balancer_type = "application"
  security_groups    = [aws_security_group.alb_sg.id]
  subnets            = var.subnet_ids

  lifecycle {
    precondition {
      condition     = length(var.subnet_ids) >= 2
      error_message = "ALB requires at least two subnets in different AZs. Please provide 2+ subnet IDs in variables.tf."
    }
  }

  tags = {
    Name = "app-alb"
  }
}

resource "aws_lb_listener" "app_listener" {
  load_balancer_arn = aws_lb.app_alb.arn
  port              = 80
  protocol          = "HTTP"

  default_action {
    type             = "forward"
    target_group_arn = aws_lb_target_group.app_tg.arn
  }
}

########################################
# Auto Scaling Group (attach to TG)
########################################
resource "aws_autoscaling_group" "app_asg" {
  name                = "app-asg"
  desired_capacity    = 2
  max_size            = 3
  min_size            = 1
  vpc_zone_identifier = var.subnet_ids
  health_check_type   = "ELB"

  launch_template {
    id      = aws_launch_template.app_lt.id
    version = "$Latest"
  }

  target_group_arns = [aws_lb_target_group.app_tg.arn]

  tag {
    key                 = "Name"
    value               = "terr-image"
    propagate_at_launch = true
  }

  depends_on = [
    aws_lb_listener.app_listener
  ]
}
